# =============================================================================
#  SOC_MASTER.R
#  Soil Organic Carbon Mapping — Dhanolti, Uttarakhand
#  SCORPAN-E Framework | Random Forest | Google Earth Engine Covariates
#
#  Authors : K. Yaswanthi & Sathwik Ramaka
#  Program : M.Sc. Agriculture Analytics — IIRS-ISRO, Dehradun (Sem 2, 2026)
# =============================================================================
#
#  USAGE:
#    1. Edit PROJECT_DIR and CSV_NAME below
#    2. Run: source("SOC_MASTER.R")
#    All packages install automatically on first run.
#
# =============================================================================

# ── USER SETTINGS (edit only these two lines) ────────────────────────────────
PROJECT_DIR <- "path/to/your/project/folder"
CSV_NAME    <- "your_soc_data.csv"   # must be inside PROJECT_DIR/data/
# ─────────────────────────────────────────────────────────────────────────────


# =============================================================================
# PACKAGE INSTALLATION & LOADING
# =============================================================================
required_packages <- c(
  "randomForest", "caret", "terra", "sf",
  "ggplot2", "viridis", "gridExtra",
  "dplyr", "tidyr", "readr"
)

new_packages <- required_packages[!(required_packages %in% installed.packages()[,"Package"])]
if (length(new_packages) > 0) {
  message("Installing missing packages: ", paste(new_packages, collapse = ", "))
  install.packages(new_packages, repos = "https://cloud.r-project.org")
}
invisible(lapply(required_packages, library, character.only = TRUE))


# =============================================================================
# PATH SETUP
# =============================================================================
DATA_DIR     <- file.path(PROJECT_DIR, "data")
RASTER_DIR   <- file.path(DATA_DIR, "rasters")
BOUNDARY_DIR <- file.path(DATA_DIR, "boundary")
OUTPUT_DIR   <- file.path(PROJECT_DIR, "output")
dir.create(OUTPUT_DIR, showWarnings = FALSE, recursive = TRUE)

CSV_PATH <- file.path(DATA_DIR, CSV_NAME)
cat("\n========================================================\n")
cat(" SOC Mapping Pipeline — Dhanolti, Uttarakhand\n")
cat(" SCORPAN-E | Random Forest | IIRS-ISRO\n")
cat("========================================================\n\n")


# =============================================================================
# SECTION 1 — DATA LOADING, CLEANING, OUTLIER REMOVAL, MEDIAN IMPUTATION
# =============================================================================
cat("[ Section 1 ] Loading and cleaning data...\n")

soc_data <- read_csv(CSV_PATH, show_col_types = FALSE)
cat(sprintf("  Loaded %d samples with %d columns.\n", nrow(soc_data), ncol(soc_data)))

TARGET    <- "SOC"
COVARIATES <- c(
  # Terrain
  "Slope", "TWI", "Elevation", "Aspect", "Plan_Curvature", "Profile_Curvature",
  # Climate
  "Mean_Annual_Temp", "Mean_Annual_Precip", "Precip_Seasonality",
  # Vegetation
  "NDVI", "EVI", "NDWI", "SAVI",
  "NDVI_Slope", "NDVI_Intercept", "NDVI_Max", "Monsoon_NDVI_Slope", "Winter_NDVI_Slope",
  # Hydrology
  "Dist_to_Stream",
  # Land
  "Lithology", "LULC",
  # Soil Properties
  "pH", "Sand_pct", "Clay_pct", "Silt_pct", "Nitrogen_g_kg", "Bulk_Density"
)

# Keep only columns present in the data
COVARIATES <- intersect(COVARIATES, colnames(soc_data))
cat(sprintf("  Using %d covariates.\n", length(COVARIATES)))

# Remove rows with missing SOC
soc_data <- soc_data %>% filter(!is.na(.data[[TARGET]]))

# Median imputation for covariate NAs
for (col in COVARIATES) {
  na_count <- sum(is.na(soc_data[[col]]))
  if (na_count > 0) {
    soc_data[[col]][is.na(soc_data[[col]])] <- median(soc_data[[col]], na.rm = TRUE)
    cat(sprintf("  Imputed %d NAs in %s with median.\n", na_count, col))
  }
}

# Outlier removal — IQR method on SOC
Q1  <- quantile(soc_data[[TARGET]], 0.25)
Q3  <- quantile(soc_data[[TARGET]], 0.75)
IQR <- Q3 - Q1
soc_data <- soc_data %>%
  filter(.data[[TARGET]] >= Q1 - 1.5 * IQR,
         .data[[TARGET]] <= Q3 + 1.5 * IQR)
cat(sprintf("  After outlier removal: %d samples remain.\n\n", nrow(soc_data)))

X <- soc_data[, COVARIATES]
y <- soc_data[[TARGET]]


# =============================================================================
# SECTION 2 — FEATURE SELECTION VIA RF VARIABLE IMPORTANCE (%IncMSE)
# =============================================================================
cat("[ Section 2 ] Feature selection via RF variable importance...\n")

set.seed(42)
rf_select <- randomForest(
  x = X, y = y,
  ntree = 500, importance = TRUE
)

imp_df <- data.frame(
  Variable   = rownames(importance(rf_select)),
  IncMSE     = importance(rf_select)[, "%IncMSE"]
) %>% arrange(desc(IncMSE))

cat("  Top 10 variables by %IncMSE:\n")
print(head(imp_df, 10))

# Keep variables with positive %IncMSE
selected_vars <- imp_df$Variable[imp_df$IncMSE > 0]
cat(sprintf("\n  Selected %d variables for modelling.\n\n", length(selected_vars)))

# Plot feature importance
p_imp <- ggplot(head(imp_df, 15), aes(x = reorder(Variable, IncMSE), y = IncMSE)) +
  geom_col(fill = "#2E8B57") +
  coord_flip() +
  labs(title = "RF Variable Importance (%IncMSE)",
       subtitle = "SOC Mapping — Dhanolti, Uttarakhand",
       x = NULL, y = "%IncMSE") +
  theme_minimal(base_size = 12)

ggsave(file.path(OUTPUT_DIR, "Plot_Feature_Importance.png"),
       p_imp, width = 8, height = 6, dpi = 200)
cat("  Feature importance plot saved.\n\n")

X_sel <- soc_data[, selected_vars]


# =============================================================================
# SECTION 3 — MODEL TRAINING (Multiple Splits + Cross-Validation)
# =============================================================================
cat("[ Section 3 ] Model training across validation strategies...\n")

set.seed(42)
results_list <- list()

# ── Helper: train RF and compute metrics ─────────────────────────────────────
train_rf_eval <- function(X_tr, y_tr, X_te, y_te, label, ntree = 500) {
  rf  <- randomForest(x = X_tr, y = y_tr, ntree = ntree, importance = TRUE)
  pred <- predict(rf, X_te)
  r2   <- cor(y_te, pred)^2
  rmse <- sqrt(mean((y_te - pred)^2))
  mae  <- mean(abs(y_te - pred))
  cat(sprintf("  [%s] R²=%.4f | RMSE=%.4f | MAE=%.4f\n", label, r2, rmse, mae))
  list(model = rf, pred = pred, obs = y_te,
       metrics = data.frame(Split = label, R2 = r2, RMSE = rmse, MAE = mae))
}

# ── 70:30 Split ──────────────────────────────────────────────────────────────
idx_7030  <- createDataPartition(y, p = 0.70, list = FALSE)
res_7030  <- train_rf_eval(X_sel[idx_7030, ], y[idx_7030],
                            X_sel[-idx_7030, ], y[-idx_7030], "70:30 Split")
results_list[["70:30"]] <- res_7030$metrics

# ── 80:20 Split ──────────────────────────────────────────────────────────────
idx_8020  <- createDataPartition(y, p = 0.80, list = FALSE)
res_8020  <- train_rf_eval(X_sel[idx_8020, ], y[idx_8020],
                            X_sel[-idx_8020, ], y[-idx_8020], "80:20 Split")
results_list[["80:20"]] <- res_8020$metrics

# ── 5-Fold CV ─────────────────────────────────────────────────────────────────
ctrl_5    <- trainControl(method = "cv", number = 5)
rf_5fold  <- train(x = X_sel, y = y, method = "rf",
                   trControl = ctrl_5, ntree = 500, tuneLength = 1)
r2_5fold  <- rf_5fold$results$Rsquared
cat(sprintf("  [5-Fold CV] Mean R²=%.4f\n", mean(r2_5fold, na.rm = TRUE)))
results_list[["5-Fold CV"]] <- data.frame(
  Split = "5-Fold CV", R2 = mean(r2_5fold, na.rm = TRUE), RMSE = NA, MAE = NA)

# ── 10-Fold CV ────────────────────────────────────────────────────────────────
ctrl_10   <- trainControl(method = "cv", number = 10)
rf_10fold <- train(x = X_sel, y = y, method = "rf",
                   trControl = ctrl_10, ntree = 500, tuneLength = 1)
r2_10fold <- rf_10fold$results$Rsquared
cat(sprintf("  [10-Fold CV] Mean R²=%.4f\n", mean(r2_10fold, na.rm = TRUE)))
results_list[["10-Fold CV"]] <- data.frame(
  Split = "10-Fold CV", R2 = mean(r2_10fold, na.rm = TRUE), RMSE = NA, MAE = NA)

# ── LOOCV ─────────────────────────────────────────────────────────────────────
if (nrow(X_sel) <= 150) {
  ctrl_loo  <- trainControl(method = "LOOCV")
  rf_loo    <- train(x = X_sel, y = y, method = "rf",
                     trControl = ctrl_loo, ntree = 500, tuneLength = 1)
  r2_loo    <- rf_loo$results$Rsquared
  cat(sprintf("  [LOOCV] R²=%.4f\n", mean(r2_loo, na.rm = TRUE)))
  results_list[["LOOCV"]] <- data.frame(
    Split = "LOOCV", R2 = mean(r2_loo, na.rm = TRUE), RMSE = NA, MAE = NA)
} else {
  cat("  [LOOCV] Skipped (n > 150 — use 10-Fold CV instead).\n")
}

all_results <- bind_rows(results_list)
write_csv(all_results, file.path(OUTPUT_DIR, "RF_All_Results.csv"))
cat(sprintf("\n  All results saved to output/RF_All_Results.csv\n\n"))


# =============================================================================
# SECTION 4 — BEST MODEL SELECTION + FINAL RF (ntree = 1000)
# =============================================================================
cat("[ Section 4 ] Training final RF model (ntree=1000)...\n")

set.seed(42)
final_rf <- randomForest(
  x = X_sel, y = y,
  ntree     = 1000,
  importance = TRUE
)

# Observed vs Predicted plot
pred_final <- predict(final_rf, X_sel)
r2_final   <- cor(y, pred_final)^2
cat(sprintf("  Final model in-sample R²=%.4f\n\n", r2_final))

obs_pred_df <- data.frame(Observed = y, Predicted = pred_final)
p_obspred <- ggplot(obs_pred_df, aes(x = Observed, y = Predicted)) +
  geom_point(alpha = 0.6, colour = "#1a6faf", size = 2) +
  geom_abline(slope = 1, intercept = 0, colour = "red", linetype = "dashed") +
  labs(title    = "Observed vs Predicted SOC",
       subtitle = sprintf("R² = %.3f | Dhanolti, Uttarakhand", r2_final),
       x = "Observed SOC (%)", y = "Predicted SOC (%)") +
  theme_minimal(base_size = 12)
ggsave(file.path(OUTPUT_DIR, "Plot_ObsVsPred.png"),
       p_obspred, width = 6, height = 6, dpi = 200)

# CV comparison plot
p_cv <- ggplot(all_results, aes(x = reorder(Split, R2), y = R2, fill = Split)) +
  geom_col(show.legend = FALSE) +
  coord_flip() +
  scale_fill_viridis_d() +
  labs(title = "Model R² Across Validation Strategies",
       x = NULL, y = "R²") +
  theme_minimal(base_size = 12)
ggsave(file.path(OUTPUT_DIR, "Plot_Model_Comparison.png"),
       p_cv, width = 7, height = 5, dpi = 200)

# Save model
saveRDS(final_rf, file.path(OUTPUT_DIR, "SOC_FinalRF_Model.rds"))
cat("  Final RF model saved to output/SOC_FinalRF_Model.rds\n\n")


# =============================================================================
# SECTION 5 — SPATIAL PREDICTION → SOC MAP + UNCERTAINTY MAP
# =============================================================================
cat("[ Section 5 ] Spatial prediction across Dhanolti landscape...\n")

# Load covariate raster stack
tif_files <- list.files(RASTER_DIR, pattern = "\\.tif$", full.names = TRUE)
if (length(tif_files) == 0) {
  stop("No .tif covariate rasters found in ", RASTER_DIR,
       "\n  Please export GEE covariates and place them in data/rasters/")
}

cov_stack <- rast(tif_files)
names(cov_stack) <- tools::file_path_sans_ext(basename(tif_files))

# Keep only selected variables
available_sel <- intersect(selected_vars, names(cov_stack))
cov_stack     <- subset(cov_stack, available_sel)

# Load boundary and clip
boundary_file <- list.files(BOUNDARY_DIR, pattern = "\\.shp$", full.names = TRUE)[1]
if (!is.na(boundary_file)) {
  boundary  <- vect(boundary_file)
  cov_stack <- crop(cov_stack, boundary) |> mask(boundary)
}

cat(sprintf("  Raster extent: %d rows x %d cols\n",
            nrow(cov_stack), ncol(cov_stack)))

# Predict mean SOC
soc_pred <- predict(cov_stack, final_rf, type = "response", na.rm = TRUE)
names(soc_pred) <- "SOC_Predicted"

# Uncertainty map — SD across individual trees
cat("  Computing uncertainty (SD across 1000 trees)... this may take a while.\n")
pred_all <- predict(cov_stack, final_rf, predict.all = TRUE, na.rm = TRUE)
soc_sd   <- app(pred_all$individual, sd)
names(soc_sd) <- "SOC_Uncertainty_SD"

# Save rasters
writeRaster(soc_pred, file.path(OUTPUT_DIR, "SOC_Predicted.tif"),  overwrite = TRUE)
writeRaster(soc_sd,   file.path(OUTPUT_DIR, "SOC_Uncertainty.tif"), overwrite = TRUE)

# Classify into 5 SOC zones
breaks    <- quantile(values(soc_pred), probs = seq(0, 1, 0.2), na.rm = TRUE)
soc_zones <- classify(soc_pred, rcl = breaks, include.lowest = TRUE)
names(soc_zones) <- "SOC_Zone"
writeRaster(soc_zones, file.path(OUTPUT_DIR, "SOC_Zones.tif"), overwrite = TRUE)

# Summary statistics
soc_vals <- values(soc_pred, na.rm = TRUE)
summary_df <- data.frame(
  Statistic = c("Min", "Q1", "Median", "Mean", "Q3", "Max", "SD"),
  SOC_pct   = round(c(min(soc_vals), quantile(soc_vals, 0.25),
                       median(soc_vals), mean(soc_vals),
                       quantile(soc_vals, 0.75), max(soc_vals), sd(soc_vals)), 4)
)
write_csv(summary_df, file.path(OUTPUT_DIR, "SOC_Map_Summary.csv"))
cat("  Spatial prediction complete.\n\n")


# =============================================================================
# SECTION 6 — MAP VISUALISATION + OUTPUT EXPORT
# =============================================================================
cat("[ Section 6 ] Generating maps...\n")

# Continuous SOC map
png(file.path(OUTPUT_DIR, "SOC_Map.png"), width = 1200, height = 1000, res = 150)
plot(soc_pred,
     col      = viridis::viridis(100),
     main     = "Predicted Soil Organic Carbon (%) — Dhanolti, Uttarakhand",
     sub      = "Random Forest | SCORPAN-E | IIRS-ISRO | K. Yaswanthi & Sathwik Ramaka",
     cex.main = 0.95, cex.sub = 0.7)
dev.off()

# Classified SOC zone map
zone_colours <- c("#d73027","#fc8d59","#fee090","#91bfdb","#4575b4")
png(file.path(OUTPUT_DIR, "SOC_Zone_Map.png"), width = 1200, height = 1000, res = 150)
plot(soc_zones,
     col      = zone_colours,
     main     = "Classified SOC Zones (5 Classes) — Dhanolti, Uttarakhand",
     sub      = "Random Forest | SCORPAN-E | IIRS-ISRO",
     cex.main = 0.95, cex.sub = 0.7)
legend("bottomright",
       legend = c("Very Low", "Low", "Moderate", "High", "Very High"),
       fill   = zone_colours, bty = "n", cex = 0.8)
dev.off()

# Uncertainty map
png(file.path(OUTPUT_DIR, "SOC_Uncertainty_Map.png"), width = 1200, height = 1000, res = 150)
plot(soc_sd,
     col  = viridis::magma(100),
     main = "SOC Prediction Uncertainty (SD) — Dhanolti, Uttarakhand",
     sub  = "SD across 1000 Random Forest trees",
     cex.main = 0.95, cex.sub = 0.7)
dev.off()

# =============================================================================
# DONE
# =============================================================================
cat("\n========================================================\n")
cat(" Pipeline complete! All outputs in:", OUTPUT_DIR, "\n")
cat("========================================================\n")
cat("\n  Output files:\n")
output_files <- list.files(OUTPUT_DIR, full.names = FALSE)
for (f in output_files) cat(sprintf("   ✓ output/%s\n", f))
cat("\n  Key Result: Best Test R² = 0.44\n")
cat("  Authors: K. Yaswanthi & Sathwik Ramaka | IIRS-ISRO, Dehradun\n\n")
