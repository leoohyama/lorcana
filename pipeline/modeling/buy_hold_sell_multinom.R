# ============================================================================
# BUY / HOLD / SELL  --  calibrated multinomial logistic (tidymodels)
#
# Produces, for every card it can score, three CALIBRATED probabilities that
# sum to 1:  P(buy), P(hold), P(sell).
#
# Label (looks HORIZON_DAYS forward from day t):
#   SELL  if the price is likely to FALL              (fwd return <= -SELL_THR)
#   BUY   if likely to RISE *and* currently at a LOW  (fwd >= +BUY_THR AND pos <= LOW_POS)
#   HOLD  otherwise (stable, or rising but already expensive)
#
# The published CALL is not the argmax of the three probabilities (that is
# almost always "hold" -- see DECISION LAYER); buy/sell each have a cutoff tuned
# out-of-sample on the walk-forward holdout, re-tuned every run.
#
# Predictors are all AS OF day t (leakage-safe): TCG price dynamics, each card's
# ALL-TIME high/low position, and -- where eBay data exists -- listing volume,
# churn (supply/demand) and the eBay/TCG premium (imputed on older days).
#
# Pipeline:
#   * BHS_SWEEP=TRUE  -> grid over {horizon x threshold}, report AUC / calibration
#                        / class-balance, then auto-pick a sensible config and
#                        persist it (bhs_config.csv) for daily sweep-off runs.
#   * ROLLING (walk-forward) recalibration: the probability calibrator is re-fit
#     on the most-recent slice preceding each scored window, so it tracks regime.
#   * BHS_PUSH=TRUE   -> write today's calibrated scores to MotherDuck.
# ============================================================================

suppressPackageStartupMessages({
  library(tidyverse); library(lubridate)
  library(DBI); library(duckdb)
  library(slider); library(moments)
  library(tidymodels); library(probably)
})
set.seed(42)

# --- knobs ------------------------------------------------------------------
# horizon/threshold precedence: explicit env var > last sweep's persisted pick
# (bhs_config.csv, written by the weekly BHS_SWEEP run) > hardcoded fallback.
CONFIG_PATH <- "data/pytorch/bhs_config.csv"
cfg <- if (file.exists(CONFIG_PATH)) read_csv(CONFIG_PATH, show_col_types = FALSE) else NULL
cfg_knob <- function(env, field, fallback) {
  v <- Sys.getenv(env, "")
  if (v != "") return(as.numeric(v))
  if (!is.null(cfg)) return(as.numeric(cfg[[field]]))
  fallback
}
if (!is.null(cfg)) message(sprintf("Using tuned config from %s (swept on %s).", CONFIG_PATH, cfg$tuned_on))
HORIZON_DAYS     <- as.integer(cfg_knob("BHS_HORIZON", "horizon", 21))
BUY_THR          <- cfg_knob("BHS_BUY_THR", "buy_thr", 0.07)
SELL_THR         <- cfg_knob("BHS_SELL_THR", "sell_thr", 0.07)
BUY_REQUIRES_LOW <- TRUE
LOW_POS          <- 0.50
MIN_HISTORY      <- 180   # min raw history to TRAIN/label a card (reliable fwd-return label + calibration)
SCORE_MIN_HISTORY <- as.integer(Sys.getenv("BHS_SCORE_MIN_HISTORY", "45"))  # min history to SCORE; newer cards get calibrated probs from the shared-dynamics model. Lower toward ~31 = thinner/imputed features
EMBARGO          <- HORIZON_DAYS
TEST_DAYS        <- 60       # future holdout window (also split into monthly walk-forward chunks)
CAL_DAYS         <- 120      # size of the recent slice used to (re)fit the calibrator -- widened from
                              # 60 so rarer classes (esp. "sell") have enough examples for beta
                              # calibration to converge; see the 2026-07-20/07-25 saturation incidents
SWEEP            <- as.logical(Sys.getenv("BHS_SWEEP", "TRUE"))
PUSH             <- as.logical(Sys.getenv("BHS_PUSH", "TRUE"))
USE_CHRONOS      <- as.logical(Sys.getenv("BHS_CHRONOS", "TRUE"))  # stack Chronos-2 forecast features

PRED <- c("log_price", "mom_7", "mom_14", "mom_30", "ma_gap_7", "ma_gap_30",
          "vol_14", "vol_30", "cv_30", "skew_30", "ac1_30",
          "pos_range", "pct_from_ath", "pct_from_atl", "pos_range_90",
          "log_active", "churn_rate", "net_flow", "ebay_prem",
          "days_since_release", "cost", "rarity", "ink_clean")
CHR_PRED <- c("chr_exp_ret", "chr_spread", "chr_p_up", "chr_p_dn")

# ============================================================================
# 1. PULL DATA
# ============================================================================
message("1. Pulling data from MotherDuck...")
md_token <- trimws(Sys.getenv("MOTHERDUCK_TOKEN"))
if (md_token == "") stop("MOTHERDUCK_TOKEN missing.")
Sys.setenv(motherduck_token = md_token)
con <- dbConnect(duckdb::duckdb())
dbExecute(con, "INSTALL motherduck; LOAD motherduck;")
dbExecute(con, "ATTACH 'md:'"); dbExecute(con, "USE my_db;")

prices <- dbGetQuery(con, sprintf("
  SELECT tcgplayer_id AS card_id, pull_date AS date, market_price AS price
  FROM justtcg_prices
  WHERE tcgplayer_id IN (SELECT tcgplayer_id FROM justtcg_prices
    GROUP BY 1 HAVING COUNT(DISTINCT pull_date) >= %d)
  ORDER BY 1, 2", SCORE_MIN_HISTORY))

# Per-card raw history length -> defines the two universes:
#   >= MIN_HISTORY days       : eligible to TRAIN/label (feat_train, below)
#   >= SCORE_MIN_HISTORY days : eligible to SCORE (the full `feat`)
# Training is unchanged from before; we only ADD newer cards at scoring time.
hist_tbl  <- prices %>% mutate(card_id = as.character(card_id)) %>%
  group_by(card_id) %>% summarise(hist_days = n_distinct(date), .groups = "drop")
train_ids <- hist_tbl %>% filter(hist_days >= MIN_HISTORY) %>% pull(card_id)

ebay <- dbGetQuery(con, "
  WITH v AS (
    SELECT l.id AS ebay_id, a.item_id, DATE(a.date_pulled) AS d, a.price_val AS px, a.listing_type
    FROM lorcana_active_listings a JOIN llm_listing_metadata l ON a.item_id = l.item_id
    WHERE l.is_valid AND l.is_graded IS FALSE AND l.card_language = 'English' AND a.price_val > 0),
  life    AS (SELECT ebay_id, item_id, MIN(d) fs, MAX(d) ls FROM v GROUP BY 1, 2),
  active  AS (SELECT ebay_id, d, COUNT(DISTINCT item_id) active FROM v GROUP BY 1, 2),
  newl    AS (SELECT ebay_id, fs AS d, COUNT(*) n_new FROM life GROUP BY 1, 2),
  reml    AS (SELECT ebay_id, ls AS d, COUNT(*) n_rem FROM life GROUP BY 1, 2),
  vp      AS (SELECT ebay_id, d, px FROM v WHERE listing_type NOT LIKE '%AUCTION%'),
  bounds  AS (SELECT ebay_id, d, COUNT(*) n, quantile_cont(px,0.25) q1, quantile_cont(px,0.75) q3
              FROM vp GROUP BY 1, 2),
  fenced  AS (SELECT vp.ebay_id, vp.d, vp.px FROM vp JOIN bounds b ON vp.ebay_id=b.ebay_id AND vp.d=b.d
              WHERE b.n >= 3 AND vp.px BETWEEN b.q1-1.5*(b.q3-b.q1) AND b.q3+1.5*(b.q3-b.q1)),
  med     AS (SELECT ebay_id, d, median(px) ebay_median FROM fenced GROUP BY 1, 2),
  maxd    AS (SELECT MAX(d) m FROM v)
  SELECT active.ebay_id, active.d AS date, active.active,
         COALESCE(newl.n_new, 0) AS n_new,
         CASE WHEN active.d < (SELECT m FROM maxd) THEN COALESCE(reml.n_rem, 0) END AS n_rem,
         med.ebay_median
  FROM active
  LEFT JOIN newl ON active.ebay_id=newl.ebay_id AND active.d=newl.d
  LEFT JOIN reml ON active.ebay_id=reml.ebay_id AND active.d=reml.d
  LEFT JOIN med  ON active.ebay_id=med.ebay_id  AND active.d=med.d")

# Chronos-2 forecast summary features (rolling-origin backfill + daily runs).
# Leakage-safe by construction: features at origin_date only use data <= origin.
chr_feats <- tryCatch(
  dbGetQuery(con, "SELECT origin_date, card_id, horizon, exp_ret, spread,
                          p_up07, p_dn07, p_up10, p_dn10
                   FROM chronos_stack_features"),
  error = function(e) data.frame())
dbDisconnect(con, shutdown = TRUE)
if (USE_CHRONOS && nrow(chr_feats) == 0) {
  message("   (chronos_stack_features empty/missing -> running WITHOUT Chronos features)")
  USE_CHRONOS <- FALSE
}
if (USE_CHRONOS) {
  chr_feats <- chr_feats %>%
    mutate(card_id = as.character(card_id), origin_date = as_date(origin_date))
  PRED <- c(PRED, CHR_PRED)
}

# As-of join: each (card, day) gets the most recent forecast made on/before that
# day, capped at 10 days stale (weekly backfill era) so imputation handles the rest.
attach_chronos <- function(df, h, thr) {
  if (!USE_CHRONOS) return(df)
  key <- if (abs(thr - 0.07) <= abs(thr - 0.10)) "07" else "10"  # nearest stored threshold
  ch <- chr_feats %>% filter(horizon == h) %>%
    transmute(card_id, origin_date,
              chr_exp_ret = exp_ret, chr_spread = spread,
              chr_p_up = .data[[paste0("p_up", key)]],
              chr_p_dn = .data[[paste0("p_dn", key)]])
  df %>%
    left_join(ch, by = join_by(card_id, closest(date >= origin_date))) %>%
    mutate(chr_stale = as.integer(date - origin_date),
           across(all_of(CHR_PRED),
                  ~ if_else(!is.na(chr_stale) & chr_stale <= 10, .x, NA_real_))) %>%
    select(-origin_date, -chr_stale)
}

static <- read_csv("data/target_cards_with_epids2.csv", show_col_types = FALSE) %>%
  filter(!str_detect(set_name, "Promo")) %>%
  transmute(card_id = as.character(tcgplayer_id), ebay_id = as.character(id),
            name, rarity, ink_clean, cost = as.numeric(cost),
            released_at = as_date(parse_date_time(released_at, orders = c("ymd", "mdy"))))

ebay <- ebay %>%
  mutate(ebay_id = as.character(ebay_id), date = as_date(date)) %>%
  inner_join(static %>% select(ebay_id, card_id), by = "ebay_id") %>%
  transmute(card_id, date, active, ebay_median,
            churn_rate = if_else(active > 0 & !is.na(n_rem), pmin(n_rem / active, 1), NA_real_),
            net_flow   = if_else(active > 0 & !is.na(n_rem), (n_new - n_rem) / active, NA_real_))

# ============================================================================
# 2. FEATURES (as of t) -- horizon-independent; label added later
# ============================================================================
message("2. Building features...")
roll_sd   <- function(x, n) slide_dbl(x, sd,   .before = n - 1, .complete = TRUE)
roll_mean <- function(x, n) slide_dbl(x, mean, .before = n - 1, .complete = TRUE)
roll_max  <- function(x, n) slide_dbl(x, max,  .before = n - 1, .complete = TRUE)
roll_min  <- function(x, n) slide_dbl(x, min,  .before = n - 1, .complete = TRUE)
roll_skew <- function(x, n) slide_dbl(x, ~ if (length(.x) > 2) skewness(.x) else NA_real_,
                                      .before = n - 1, .complete = TRUE)
roll_ac1  <- function(x, n) slide_dbl(x, ~ if (sum(!is.na(.x)) > 3)
                                        suppressWarnings(cor(head(.x,-1), tail(.x,-1), use="complete.obs"))
                                      else NA_real_, .before = n - 1, .complete = TRUE)
safe_div  <- function(a, b) if_else(b == 0, 0.5, a / b)

feat <- prices %>%
  mutate(card_id = as.character(card_id), date = as_date(date), price = as.numeric(price)) %>%
  group_by(card_id) %>%
  complete(date = seq.Date(min(date), max(date), by = "day")) %>%
  fill(price, .direction = "down") %>%
  arrange(date, .by_group = TRUE) %>%
  mutate(
    ret_1 = price / lag(price, 1) - 1, log_price = log(price),
    mom_7  = price / lag(price, 7)  - 1, mom_14 = price / lag(price, 14) - 1,
    mom_30 = price / lag(price, 30) - 1,
    ma_gap_7  = price / roll_mean(price, 7)  - 1, ma_gap_30 = price / roll_mean(price, 30) - 1,
    vol_14 = roll_sd(ret_1, 14), vol_30 = roll_sd(ret_1, 30),
    cv_30  = roll_sd(price, 30) / roll_mean(price, 30),
    skew_30 = roll_skew(price, 30), ac1_30 = roll_ac1(ret_1, 30),
    ath = cummax(price), atl = cummin(price),
    pos_range   = safe_div(price - atl, ath - atl),
    pct_from_ath = price / ath - 1, pct_from_atl = price / atl - 1,
    pos_range_90 = safe_div(price - roll_min(price, 90), roll_max(price, 90) - roll_min(price, 90))
  ) %>% ungroup()

feat <- feat %>%
  left_join(ebay, by = c("card_id", "date")) %>%
  group_by(card_id) %>% arrange(date, .by_group = TRUE) %>%
  mutate(log_active = log1p(active), ebay_prem = log(ebay_median / price)) %>%
  fill(ebay_prem, .direction = "down") %>% ungroup() %>%
  left_join(static %>% select(card_id, name, rarity, ink_clean, cost, released_at), by = "card_id") %>%
  mutate(days_since_release = pmax(0L, as.integer(date - released_at))) %>%
  filter(!is.na(vol_30), !is.na(skew_30), !is.na(mom_30), !is.na(pos_range), !is.na(rarity))

# Veterans-only frame for training/labeling; the full `feat` (every card with a
# complete feature window) is used for the final scoring pass, so newer cards
# also receive calibrated probabilities from the same shared-dynamics model.
feat_train <- feat %>% filter(card_id %in% train_ids)
message(sprintf("   %d cards scoreable | %d eligible to train (>= %d days history)",
                n_distinct(feat$card_id), n_distinct(feat_train$card_id), MIN_HISTORY))

# ---- helpers ---------------------------------------------------------------
make_labeled <- function(df, horizon, buy_thr, sell_thr) {
  df %>% group_by(card_id) %>% arrange(date, .by_group = TRUE) %>%
    mutate(fwd_ret = lead(price, horizon) / price - 1) %>% ungroup() %>%
    mutate(label = case_when(
      fwd_ret <= -sell_thr ~ "sell",
      fwd_ret >=  buy_thr & (!BUY_REQUIRES_LOW | pos_range <= LOW_POS) ~ "buy",
      TRUE ~ "hold"),
      label = factor(label, levels = c("buy", "hold", "sell")))
}

# No impute/normalize step: XGBoost learns an optimal default split direction for
# missing values natively (median-imputing churn_rate/net_flow/ebay_prem would
# throw away the signal in "no eBay listings that day"), and tree splits are
# scale-invariant so normalization is a no-op here.
recipe_for <- function(train_df) {
  recipe(label ~ ., data = train_df %>% select(label, card_id, name, date, all_of(PRED))) %>%
    update_role(card_id, name, date, new_role = "id") %>%
    step_novel(all_nominal_predictors()) %>% step_dummy(all_nominal_predictors()) %>%
    step_zv(all_predictors())
}

# Clip predicted probabilities off exact 0/1 before calibrating. glmnet can emit
# probs at ~1.0 (near class separation); those blow up beta's internal log(1-p)
# (-> beta fails) and give isotonic exact ties it collapses into a 0/1 step. A
# tiny inward clip keeps every calibrator well-conditioned. Records which method
# was actually used in the returned object's attributes for the health check.
CAL_EPS <- 1e-3
clip_preds <- function(df) {
  cols <- c(".pred_buy", ".pred_hold", ".pred_sell")
  m <- as.matrix(df[cols]); m <- pmin(pmax(m, CAL_EPS), 1 - CAL_EPS); m <- m / rowSums(m)
  df[cols] <- m; df
}

# Final output clamp: keep each prob in [CLAMP_LO, CLAMP_HI], renormalize -> no
# degenerate 0/1. CLAMP_LO was 0.01 until 2026-12-10, but in a falling market the
# honest P(buy) for most cards is well under 1%, so the old floor pinned ~90% of
# cards to an identical 0.010 and erased the buy ranking. 0.001 keeps it.
CLAMP_LO <- 0.001; CLAMP_HI <- 0.98
clamp_norm <- function(df) {
  m <- as.matrix(df[c(".pred_buy", ".pred_hold", ".pred_sell")])
  m <- pmin(pmax(m, CLAMP_LO), CLAMP_HI); m <- m / rowSums(m)
  df$.pred_buy <- m[, 1]; df$.pred_hold <- m[, 2]; df$.pred_sell <- m[, 3]; df
}

# ---- DECISION LAYER ----------------------------------------------------------
# Why not argmax: "hold" is ~80-85% of labels, so a *well-calibrated* model almost
# never puts P(buy) or P(sell) above P(hold) -- argmax collapses to "always hold"
# even when the model ranks cards well (2026-12-10 audit: holdout Spearman 0.40
# between p_buy - p_sell and the realized 30d return, yet 248/252 cards called
# hold and zero buys since late October).
#
# Instead each action class gets its own probability cutoff, tuned out-of-sample
# on the walk-forward holdout: the F1-best cutoff among those whose calls hit at
# least MIN_LIFT x the class base rate with >= MIN_CALLS calls. Cutoffs re-tune on
# every run, so they follow the regime (a bull market lowers the buy bar on its own).
MIN_LIFT  <- 2
MIN_CALLS <- 30
tune_cutoff <- function(pooled, k) {
  s <- pooled[[paste0(".pred_", k)]]; y <- pooled$label == k; base <- mean(y)
  if (sum(y) < 5) return(NA_real_)
  cand <- sort(unique(quantile(s, seq(0.50, 0.995, 0.005), names = FALSE)))
  best <- NA_real_; best_f1 <- -1
  for (t in cand) {
    sel <- s >= t; n <- sum(sel); tp <- sum(sel & y)
    if (n < MIN_CALLS || tp == 0) next
    prec <- tp / n; rec <- tp / sum(y)
    if (prec / base < MIN_LIFT) next
    f1 <- 2 * prec * rec / (prec + rec)
    if (f1 > best_f1) { best_f1 <- f1; best <- t }
  }
  best
}
# buy if P(buy) clears its bar, sell if P(sell) clears its bar; when both do (rare)
# the one cleared by the wider relative margin wins; otherwise hold.
decide <- function(pb, ps, cut_buy, cut_sell) {
  rb <- if (is.na(cut_buy))  rep(0, length(pb)) else pb / cut_buy
  rs <- if (is.na(cut_sell)) rep(0, length(ps)) else ps / cut_sell
  case_when(rb >= 1 & rb >= rs ~ "buy", rs >= 1 ~ "sell", TRUE ~ "hold")
}

# Calibrator cascade, smoothest first: beta (parametric, no saturation) ->
# bootstrapped isotonic (averages many isotonic fits, so far fewer step ties than
# plain isotonic) -> plain isotonic (always solvable, last resort). Whichever
# succeeds is tagged via attr(, "cal_method") so downstream can flag a fallback.
fit_calibrator <- function(preds_df) {
  preds_df <- clip_preds(preds_df)
  tag <- function(obj, m) { attr(obj, "cal_method") <- m; obj }
  tryCatch(
    tag(cal_estimate_beta(preds_df, truth = label, estimate = dplyr::starts_with(".pred_")), "beta"),
    error = function(e1) {
      message("   (beta calibration failed: ", conditionMessage(e1), " -> isotonic_boot)")
      tryCatch(
        tag(cal_estimate_isotonic_boot(preds_df, truth = label,
                                       estimate = dplyr::starts_with(".pred_")), "isotonic_boot"),
        error = function(e2) {
          message("   (isotonic_boot failed: ", conditionMessage(e2), " -> isotonic)")
          tag(cal_estimate_isotonic(preds_df, truth = label,
                                    estimate = dplyr::starts_with(".pred_")), "isotonic")
        })
    })
}

# Model hyperparameters are only tuned on sweep day (BHS_SWEEP=TRUE); daily runs
# load the persisted pick from CONFIG_PATH and skip tune_grid() entirely. XGBoost's
# per-fit cost is high enough (vs. glmnet) that re-tuning on every daily run would
# blow well past the "finishes in a couple minutes" daily budget.
HP_COLS <- c("trees", "tree_depth", "learn_rate", "min_n", "loss_reduction", "sample_size")

tune_best <- function(train_df, grid_size = 20) {
  wf <- workflow() %>% add_recipe(recipe_for(train_df)) %>%
    add_model(boost_tree(trees = tune(), tree_depth = tune(), learn_rate = tune(),
                          min_n = tune(), loss_reduction = tune(), sample_size = tune()) %>%
                set_engine("xgboost") %>% set_mode("classification"))

  if (!SWEEP && !is.null(cfg) && all(HP_COLS %in% names(cfg))) {
    message("   Using persisted model hyperparameters (skip tuning).")
    best <- cfg %>% transmute(trees = as.integer(trees), tree_depth = as.integer(tree_depth),
                              learn_rate = as.numeric(learn_rate), min_n = as.integer(min_n),
                              loss_reduction = as.numeric(loss_reduction),
                              sample_size = as.numeric(sample_size))
    return(list(wf = wf, best = best, cv_auc = suppressWarnings(as.numeric(cfg$auc[1]))))
  }

  folds <- sliding_period(train_df %>% arrange(date), index = date,
                          period = "month", lookback = Inf, assess_stop = 1, skip = 1)
  # grid_space_filling (not grid_regular): a full factorial grid over 6 hyperparameters
  # would explode combinatorially; a space-filling design gives better coverage per fit.
  params <- extract_parameter_set_dials(wf) %>%
    update(trees          = trees(c(50L, 500L)),
           tree_depth     = tree_depth(c(2L, 8L)),
           learn_rate     = learn_rate(c(-3, -0.5)),
           min_n          = min_n(c(5L, 40L)),
           loss_reduction = loss_reduction(c(-6, 1)),
           sample_size    = sample_prop(c(0.5, 1)))
  grid  <- grid_space_filling(params, size = grid_size)
  tuned <- tune_grid(wf, resamples = folds, grid = grid,
                     metrics = metric_set(roc_auc), control = control_grid(save_pred = FALSE))
  list(wf = wf, best = select_best(tuned, metric = "roc_auc"),
       cv_auc = show_best(tuned, metric = "roc_auc", n = 1)$mean)
}

# WALK-FORWARD calibrated evaluation: model fixed (fit on pre-test data); the
# beta calibrator is re-fit on the CAL_DAYS immediately before each monthly
# test chunk, tracking regime. Returns pooled calibrated predictions + metrics.
walkforward_eval <- function(labeled, wf, best, train_end, test_start) {
  mfit <- fit(finalize_workflow(wf, best), data = labeled %>% filter(date <= train_end))
  test <- labeled %>% filter(date > test_start) %>% mutate(mon = floor_date(date, "month"))
  out <- list()
  for (m in sort(unique(test$mon))) {
    chunk <- test %>% filter(mon == m)
    cal_slice <- labeled %>% filter(date < min(chunk$date), date >= min(chunk$date) - CAL_DAYS)
    if (nrow(cal_slice) < 200) next
    cmod <- fit_calibrator(augment(mfit, cal_slice))
    out[[as.character(m)]] <- cal_apply(clip_preds(augment(mfit, chunk)), cmod)
  }
  pooled <- bind_rows(out)
  list(mfit = mfit,
       auc  = roc_auc(pooled, label, .pred_buy, .pred_hold, .pred_sell)$.estimate,
       brier = brier_class(pooled, label, .pred_buy, .pred_hold, .pred_sell)$.estimate,
       logloss = mn_log_loss(pooled, label, .pred_buy, .pred_hold, .pred_sell)$.estimate,
       pooled = pooled)
}

# ============================================================================
# 3. SWEEP horizon x threshold -> auto-pick a sensible config
# ============================================================================
choose <- list(h = HORIZON_DAYS, buy = BUY_THR, sell = SELL_THR)
if (SWEEP) {
  message("3. Sweeping horizon x threshold...")
  grid_cfg <- expand_grid(h = c(14L, 21L, 30L), thr = c(0.07, 0.10))
  res <- pmap_dfr(grid_cfg, function(h, thr) {
    lab <- make_labeled(attach_chronos(feat_train, h, thr), h, thr, thr) %>% filter(!is.na(fwd_ret))
    max_d <- max(lab$date); ts <- max_d - TEST_DAYS; te <- ts - h
    tr <- lab %>% filter(date <= te)
    tb <- tune_best(tr, grid_size = 8)
    ev <- walkforward_eval(lab, tb$wf, tb$best, te, ts)
    bal <- lab %>% count(label) %>% mutate(p = n / sum(n))
    tibble(horizon = h, thr = thr,
           buy_pct = round(100 * bal$p[bal$label == "buy"], 1),
           sell_pct = round(100 * bal$p[bal$label == "sell"], 1),
           auc = round(ev$auc, 3), brier = round(ev$brier, 3), logloss = round(ev$logloss, 3))
  })
  cat("\n---------------- horizon x threshold sweep (walk-forward) ----------------\n")
  print(res, n = 50)
  # pick: best AUC among configs with buy% and sell% both >= 8% (actionable balance)
  ok <- res %>% filter(buy_pct >= 8, sell_pct >= 8)
  if (nrow(ok) == 0) ok <- res
  pick <- ok %>% slice_max(auc, n = 1)
  choose <- list(h = pick$horizon, buy = pick$thr, sell = pick$thr)
  cat(sprintf("\n>> chosen config: horizon=%d, buy/sell threshold=+/-%.0f%% (AUC %.3f, buy %.1f%%, sell %.1f%%)\n\n",
              choose$h, 100 * choose$buy, pick$auc, pick$buy_pct, pick$sell_pct))
  # horizon/threshold + model hyperparameters are persisted together, below,
  # after section 4 re-tunes on the full chosen config (not the coarse per-combo
  # fit above) -- that's the more representative fit and the one daily runs reuse.
}

# ============================================================================
# 4. FINAL MODEL on the chosen config + walk-forward calibrated holdout
# ============================================================================
message("4. Final model on chosen config...")
HORIZON_DAYS <- choose$h; BUY_THR <- choose$buy; SELL_THR <- choose$sell; EMBARGO <- HORIZON_DAYS
labeled <- make_labeled(attach_chronos(feat_train, HORIZON_DAYS, BUY_THR),
                        HORIZON_DAYS, BUY_THR, SELL_THR) %>% filter(!is.na(fwd_ret))
max_date <- max(labeled$date); test_start <- max_date - TEST_DAYS; train_end <- test_start - EMBARGO
tb <- tune_best(labeled %>% filter(date <= train_end), grid_size = 20)
ev <- walkforward_eval(labeled, tb$wf, tb$best, train_end, test_start)

cat("\n============== BUY / HOLD / SELL  (calibrated XGBoost) ==============\n")
cat(sprintf("  Horizon %dd | buy>=+%.0f%% & pos<=%.2f | sell<=-%.0f%%\n",
            HORIZON_DAYS, 100*BUY_THR, LOW_POS, 100*SELL_THR))
cat(sprintf("  best trees=%d depth=%d lr=%.4g min_n=%d loss_red=%.3g sample=%.2f | rolling-CV AUC=%s\n",
            tb$best$trees, tb$best$tree_depth, tb$best$learn_rate, tb$best$min_n,
            tb$best$loss_reduction, tb$best$sample_size,
            if (is.na(tb$cv_auc)) "n/a (persisted)" else sprintf("%.3f", tb$cv_auc)))
cat(sprintf("  WALK-FORWARD holdout macro-AUC : %.3f\n", ev$auc))
cat(sprintf("  Calibrated Brier               : %.3f\n", ev$brier))
cat(sprintf("  Calibrated log-loss            : %.3f\n", ev$logloss))
cat("======================================================================\n\n")

# Persist horizon/threshold + model hyperparameters together so daily (sweep-off)
# runs reuse this exact config until the next sweep. Uses ev$auc (the full
# walk-forward AUC on the actually-chosen config) rather than the coarse
# per-combo AUC from the sweep loop above -- more representative of what
# daily runs will actually see.
if (SWEEP) {
  write_csv(tibble(horizon = HORIZON_DAYS, buy_thr = BUY_THR, sell_thr = SELL_THR,
                   auc = round(ev$auc, 3), tuned_on = Sys.Date(),
                   trees = tb$best$trees, tree_depth = tb$best$tree_depth,
                   learn_rate = tb$best$learn_rate, min_n = tb$best$min_n,
                   loss_reduction = tb$best$loss_reduction, sample_size = tb$best$sample_size),
           CONFIG_PATH)
  message(sprintf("   chosen config + hyperparameters persisted to %s", CONFIG_PATH))
}

cat("Calibration of P(buy) on walk-forward holdout (pred vs empirical):\n")
ev$pooled %>% mutate(bin = cut(.pred_buy, breaks = seq(0, 1, 0.1), include.lowest = TRUE)) %>%
  group_by(bin) %>% summarise(n = n(), mean_pred = round(mean(.pred_buy), 3),
            emp_buy = round(mean(label == "buy"), 3), .groups = "drop") %>%
  filter(n > 0) %>% print(n = 20)

# ============================================================================
# 4b. DECISION CUTOFFS + TRACK RECORD (see "DECISION LAYER" above)
#     Deployed cutoffs are tuned on the whole walk-forward holdout. The track
#     record shown to users is CROSS-FITTED so it isn't graded on its own answer
#     key: each holdout month is called with cutoffs tuned on the other months.
# ============================================================================
pooled_c <- clamp_norm(ev$pooled) %>% mutate(mon = floor_date(date, "month"))
CUT_BUY  <- tune_cutoff(pooled_c, "buy")
CUT_SELL <- tune_cutoff(pooled_c, "sell")
BASE_BUY <- mean(pooled_c$label == "buy"); BASE_SELL <- mean(pooled_c$label == "sell")

mons <- sort(unique(pooled_c$mon))
xfit <- if (length(mons) >= 2) {
  map_dfr(mons, function(m) {
    tr <- pooled_c %>% filter(mon != m); te <- pooled_c %>% filter(mon == m)
    te %>% mutate(call = decide(.pred_buy, .pred_sell, tune_cutoff(tr, "buy"), tune_cutoff(tr, "sell")))
  })
} else {  # single chunk: nothing to cross-fit against -> in-sample (flagged in log)
  message("   (holdout has one month only -> track record is in-sample)")
  pooled_c %>% mutate(call = decide(.pred_buy, .pred_sell, CUT_BUY, CUT_SELL))
}
track <- xfit %>% group_by(call) %>%
  summarise(n = n(), hit = mean(label == call), avg_ret = mean(fwd_ret),
            pct_up = mean(fwd_ret > 0), pct_down = mean(fwd_ret < 0), .groups = "drop")
tr_get <- function(k, col) { v <- track[[col]][track$call == k]; if (length(v)) v else NA_real_ }

cat(sprintf("\nDecision cutoffs (tuned on %s..%s holdout): buy if P(buy) >= %s | sell if P(sell) >= %s\n",
            min(pooled_c$date), max(pooled_c$date),
            ifelse(is.na(CUT_BUY), "never", sprintf("%.3f", CUT_BUY)),
            ifelse(is.na(CUT_SELL), "never", sprintf("%.3f", CUT_SELL))))
cat(sprintf("Holdout base rates: buy %.1f%% | sell %.1f%%\n", 100 * BASE_BUY, 100 * BASE_SELL))
cat("Cross-fitted track record of each call over the next", HORIZON_DAYS, "days:\n")
print(track %>% mutate(across(c(hit, avg_ret, pct_up, pct_down), ~ round(.x, 3))))

# ============================================================================
# 5. SCORE THE MOST RECENT DAY FOR EVERY CARD (calibrated)
#    Deploy model is fit on all labeled history EXCEPT the last CAL_DAYS, whose
#    out-of-sample predictions fit the calibrator -- model + calibrator stay
#    consistent, and probabilities are clamped off 0/1 for stability.
# ============================================================================
message("\n5. Scoring latest day per card (calibrated)...")
cal_cut      <- max(labeled$date) - CAL_DAYS
deploy_model <- fit(finalize_workflow(tb$wf, tb$best), data = labeled %>% filter(date <= cal_cut))
cal_deploy   <- fit_calibrator(augment(deploy_model, labeled %>% filter(date > cal_cut)))

# SAFETY GATE: returns a character vector of problems (empty = healthy). A broken
# calibrator (e.g. isotonic collapsing a wide raw range into a 0/1 step) shows up
# as a large mass of cards pinned at the clamp ceiling -- healthy runs sit near
# ~0.4% (1/283); the 2026-07-20 incident hit 15.5%. We refuse to publish when the
# output carries this signature so degenerate probabilities never reach the dash.
MAX_CEILING_FRAC <- 0.08   # fail if >8% of cards are pinned at the clamp ceiling
validate_scores <- function(s) {
  probs <- as.matrix(s[c("p_buy", "p_hold", "p_sell")])
  issues <- character(0)
  if (any(!is.finite(probs)))
    issues <- c(issues, sprintf("%d non-finite probabilities", sum(!is.finite(probs))))
  bad_sum <- abs(rowSums(probs) - 1) > 0.02          # NA on any non-finite row (already flagged above)
  if (any(bad_sum, na.rm = TRUE))
    issues <- c(issues, sprintf("%d rows whose probabilities do not sum to 1", sum(bad_sum, na.rm = TRUE)))
  maxp <- do.call(pmax, as.data.frame(probs))
  frac_ceiling <- mean(maxp >= CLAMP_HI - 1e-6, na.rm = TRUE)
  if (isTRUE(frac_ceiling > MAX_CEILING_FRAC))
    issues <- c(issues, sprintf(
      "%.1f%% of cards pinned at the clamp ceiling %.2f (limit %.0f%%) -- calibration-saturation signature",
      100 * frac_ceiling, CLAMP_HI, 100 * MAX_CEILING_FRAC))
  issues
}

score_df <- feat %>% group_by(card_id) %>% slice_max(date, n = 1) %>% ungroup() %>%
  attach_chronos(HORIZON_DAYS, BUY_THR) %>%
  select(card_id, name, date, all_of(PRED))
scored <- augment(deploy_model, score_df) %>% clip_preds() %>% cal_apply(cal_deploy) %>% clamp_norm() %>%
  left_join(hist_tbl, by = "card_id") %>%
  transmute(card_id, name, score_date = date, horizon = HORIZON_DAYS,
            p_buy = round(.pred_buy, 3), p_hold = round(.pred_hold, 3), p_sell = round(.pred_sell, 3),
            call = decide(.pred_buy, .pred_sell, CUT_BUY, CUT_SELL),
            hist_days, days_since_release = as.integer(days_since_release),
            is_new = !(card_id %in% train_ids))   # TRUE = outside training universe -> extrapolated

# today's decisiveness: how peaked the calls are (0.33 = coin-flip, 1 = certain)
avg_conf <- mean(pmax(scored$p_buy, scored$p_hold, scored$p_sell))
n_new    <- sum(scored$is_new)
call_n   <- table(factor(scored$call, levels = c("buy", "hold", "sell")))
cat(sprintf("\nToday's calls: %d buy | %d hold | %d sell\n", call_n[["buy"]], call_n[["hold"]], call_n[["sell"]]))
if (call_n[["hold"]] == nrow(scored))
  message("   NOTE: every card is HOLD today -- no card clears either cutoff (check the cutoffs above).")

# --- SAFETY GATE: never publish degenerate scores -------------------------
# Runs BEFORE the CSV write and the MotherDuck push, so a bad run leaves both the
# committed CSV and the live table untouched, and fails the job loudly (non-zero
# exit) instead of silently overwriting good data on the dashboard.
cal_method <- attr(cal_deploy, "cal_method") %||% "unknown"
message(sprintf("   deploy calibrator: %s | cards at clamp ceiling: %d/%d",
                cal_method, sum(pmax(scored$p_buy, scored$p_hold, scored$p_sell) >= CLAMP_HI - 1e-6),
                nrow(scored)))
issues <- validate_scores(scored)
if (length(issues) > 0) {
  reject_path <- "data/pytorch/buy_hold_sell_scores_REJECTED.csv"  # not auto-committed; for inspection
  write_csv(scored, reject_path)
  message("\n!! SCORE VALIDATION FAILED -- refusing to publish (last-good CSV + MotherDuck rows preserved):")
  for (p in issues) message("     - ", p)
  stop(sprintf("Degenerate scores (calibrator=%s); wrote %s for inspection. Not overwriting production data.",
               cal_method, reject_path))
}

write_csv(scored, "data/pytorch/buy_hold_sell_scores.csv")
cat(sprintf("\nScored %d cards (%d new / outside training universe) -> data/pytorch/buy_hold_sell_scores.csv (avg confidence %.1f%%)\n",
            nrow(scored), n_new, 100 * avg_conf))
cat("\nStrongest BUY signals right now:\n")
print(scored %>% arrange(desc(p_buy)) %>% select(name, p_buy, p_hold, p_sell, call, is_new) %>% head(10), n = 10)
cat("\nStrongest SELL signals right now:\n")
print(scored %>% arrange(desc(p_sell)) %>% select(name, p_buy, p_hold, p_sell, call, is_new) %>% head(10), n = 10)
if (n_new > 0) {
  cat("\nNEW-card calls (extrapolated -- treat with caution until outcomes accrue):\n")
  print(scored %>% filter(is_new) %>% arrange(desc(pmax(p_buy, p_sell))) %>%
        select(name, hist_days, days_since_release, p_buy, p_hold, p_sell, call) %>% head(15), n = 15)
}

# ============================================================================
# 6. PUSH TO MOTHERDUCK (idempotent per run_date)
# ============================================================================
if (PUSH) {
  message("\n6. Pushing scores to MotherDuck...")
  run_date <- Sys.Date()
  # Table schema unchanged: new cards are pushed alongside veterans (the extra
  # is_new/hist_days columns stay in the CSV). If you want the dashboard to flag
  # newer cards, join released_at / history there, or add an is_new column later.
  push_df <- scored %>% mutate(run_date = run_date) %>%
    select(run_date, score_date, card_id, name, horizon, p_buy, p_hold, p_sell, call)
  con <- dbConnect(duckdb::duckdb())
  dbExecute(con, "INSTALL motherduck; LOAD motherduck;")
  dbExecute(con, "ATTACH 'md:'"); dbExecute(con, "USE my_db;")
  dbExecute(con, "CREATE TABLE IF NOT EXISTS buy_hold_sell_scores (
      run_date DATE, score_date DATE, card_id VARCHAR, name VARCHAR, horizon INTEGER,
      p_buy DOUBLE, p_hold DOUBLE, p_sell DOUBLE, call VARCHAR)")
  dbExecute(con, sprintf("DELETE FROM buy_hold_sell_scores WHERE run_date = '%s'", run_date))
  duckdb::dbWriteTable(con, "buy_hold_sell_scores", push_df, append = TRUE)
  n <- dbGetQuery(con, sprintf("SELECT COUNT(*) n FROM buy_hold_sell_scores WHERE run_date='%s'", run_date))$n

  # --- model health metrics (one row per run) so the dashboard can show how the
  #     model is doing at a glance: discrimination (AUC), calibration (Brier),
  #     and today's decisiveness (avg_confidence). ---
  metrics_row <- data.frame(
    run_date = run_date, horizon = HORIZON_DAYS,
    auc = round(ev$auc, 3), brier = round(ev$brier, 3), logloss = round(ev$logloss, 3),
    cv_auc = round(tb$cv_auc, 3),
    buy_pct = round(100 * mean(labeled$label == "buy"), 1),
    sell_pct = round(100 * mean(labeled$label == "sell"), 1),
    hold_pct = round(100 * mean(labeled$label == "hold"), 1),
    n_examples = nrow(labeled), avg_confidence = round(avg_conf, 3),
    # decision layer + plain-language track record for the dashboard (2026-12-10)
    cut_buy = CUT_BUY, cut_sell = CUT_SELL, move_thr = BUY_THR,
    base_buy = round(BASE_BUY, 4), base_sell = round(BASE_SELL, 4),
    n_buy_today = as.integer(call_n[["buy"]]), n_hold_today = as.integer(call_n[["hold"]]),
    n_sell_today = as.integer(call_n[["sell"]]),
    tr_buy_n = as.integer(tr_get("buy", "n")), tr_buy_hit = tr_get("buy", "hit"),
    tr_buy_ret = tr_get("buy", "avg_ret"), tr_buy_up = tr_get("buy", "pct_up"),
    tr_sell_n = as.integer(tr_get("sell", "n")), tr_sell_hit = tr_get("sell", "hit"),
    tr_sell_ret = tr_get("sell", "avg_ret"), tr_sell_down = tr_get("sell", "pct_down"),
    tr_hold_n = as.integer(tr_get("hold", "n")), tr_hold_ret = tr_get("hold", "avg_ret"),
    tr_start = min(pooled_c$date), tr_end = max(pooled_c$date)
  )
  dbExecute(con, "CREATE TABLE IF NOT EXISTS buy_hold_sell_metrics (
      run_date DATE, horizon INTEGER, auc DOUBLE, brier DOUBLE, logloss DOUBLE, cv_auc DOUBLE,
      buy_pct DOUBLE, sell_pct DOUBLE, hold_pct DOUBLE, n_examples INTEGER, avg_confidence DOUBLE)")
  new_cols <- c(cut_buy = "DOUBLE", cut_sell = "DOUBLE", move_thr = "DOUBLE", base_buy = "DOUBLE", base_sell = "DOUBLE",
                n_buy_today = "INTEGER", n_hold_today = "INTEGER", n_sell_today = "INTEGER",
                tr_buy_n = "INTEGER", tr_buy_hit = "DOUBLE", tr_buy_ret = "DOUBLE", tr_buy_up = "DOUBLE",
                tr_sell_n = "INTEGER", tr_sell_hit = "DOUBLE", tr_sell_ret = "DOUBLE", tr_sell_down = "DOUBLE",
                tr_hold_n = "INTEGER", tr_hold_ret = "DOUBLE", tr_start = "DATE", tr_end = "DATE")
  for (nm in names(new_cols))
    dbExecute(con, sprintf("ALTER TABLE buy_hold_sell_metrics ADD COLUMN IF NOT EXISTS %s %s", nm, new_cols[[nm]]))
  dbExecute(con, sprintf("DELETE FROM buy_hold_sell_metrics WHERE run_date = '%s'", run_date))
  duckdb::duckdb_register(con, "metrics_row_tmp", metrics_row)
  dbExecute(con, "INSERT INTO buy_hold_sell_metrics BY NAME SELECT * FROM metrics_row_tmp")
  duckdb::duckdb_unregister(con, "metrics_row_tmp")

  dbDisconnect(con, shutdown = TRUE)
  cat(sprintf("Pushed %d rows to buy_hold_sell_scores + metrics (AUC %.3f) for run_date %s.\n",
              n, ev$auc, run_date))
}
