# ==============================================================================
# SECTION 1: R BACKEND DATA PIPELINE & PRE-FILTERING (Runs Once at Build)
# ==============================================================================

library(tidyverse)
library(jsonlite)
library(httr)
library(DBI)
library(duckdb)

# --- 1.1 Environment Variable & Auth Guard ---
md_token <- trimws(Sys.getenv("MOTHERDUCK_TOKEN"))
if (md_token == "") {
  stop("MotherDuck token missing! The dashboard cannot fetch current data.")
}

# --- 1.2 Target Roster Dictionary Prep ---
master_dict <- read_csv("data/target_cards_with_epids2.csv", show_col_types = FALSE) %>%
  mutate(
    id = as.character(id), 
    target_num = as.character(collector_number),
    tcgplayer_id = as.integer(tcgplayer_id), 
    cardname = paste(name, replace_na(version, ""), rarity, collector_number, sep = " - "),
    folder_name = str_replace_all(set_name, "[ ']", "_"),
    image_path = paste0("data/enchanteds/images/", folder_name, "/", id, ".avif")
  ) %>%
  distinct(id, .keep_all = TRUE)

# --- 1.3 MotherDuck Engine Attachment ---
Sys.setenv(motherduck_token = md_token)

# Connect to a plain local duckdb session first (no "md:" shortcut)
con <- dbConnect(duckdb::duckdb())

# Explicitly install + load motherduck — don't rely on dbdir="md:..." to autoload it
dbExecute(con, "INSTALL motherduck;")
dbExecute(con, "LOAD motherduck;")
dbExecute(con, "INSTALL icu; LOAD icu;")

# Explicitly attach the MotherDuck database, then switch into it
dbExecute(con, "ATTACH 'md:my_db' AS my_db;")
dbExecute(con, "USE my_db;")

# --- 1.8 Fetch Core Dashboard Data (Latest Production Inferences Only) ---
global_stats <- tryCatch({
  dbGetQuery(con, "
    SELECT 
      (SELECT COUNT(DISTINCT item_id) FROM lorcana_active_listings) as total_ebay_listings,
      (SELECT COUNT(DISTINCT DATE(date_pulled)) FROM lorcana_active_listings) as ebay_days,
      (SELECT COUNT(DISTINCT pull_date) FROM justtcg_prices) as tcg_days,
      (SELECT CAST(MAX(pull_date) AS DATE) FROM justtcg_prices)::VARCHAR as last_updated
  ")
}, error = function(e) data.frame(total_ebay_listings=0, ebay_days=0, tcg_days=0, last_updated=NA_character_))

# --- 1.8.1 Fetch Daily Listing Churn (Past 60 Days) ---
daily_churn <- tryCatch({
  dbGetQuery(con, "
    WITH listing_lifecycle AS (
      SELECT 
        item_id,
        MIN(DATE(date_pulled)) AS first_seen,
        MAX(DATE(date_pulled)) AS last_seen
      FROM lorcana_active_listings
      GROUP BY item_id
    ),
    date_series AS (
      SELECT UNNEST(generate_series(CURRENT_DATE - INTERVAL '7 days', CURRENT_DATE, INTERVAL '1 day'))::DATE AS event_date
    ),
    arrivals AS (
      SELECT first_seen AS event_date, COUNT(*) AS new_listings
      FROM listing_lifecycle
      GROUP BY first_seen
    ),
    departures AS (
      SELECT (last_seen + INTERVAL '1 day')::DATE AS event_date, COUNT(*) AS disappeared_listings
      FROM listing_lifecycle
      GROUP BY last_seen
    )
    SELECT 
      s.event_date::VARCHAR as event_date,
      COALESCE(a.new_listings, 0) AS new_listings,
      COALESCE(d.disappeared_listings, 0) AS disappeared_listings
    FROM date_series s
    LEFT JOIN arrivals a ON s.event_date = a.event_date
    LEFT JOIN departures d ON s.event_date = d.event_date
    ORDER BY s.event_date ASC
  ")
}, error = function(e) data.frame(event_date=character(), new_listings=numeric(), disappeared_listings=numeric()))

latest_prices <- dbGetQuery(con, "SELECT DISTINCT ON (tcgplayer_id) tcgplayer_id, market_price, pull_date FROM justtcg_prices ORDER BY tcgplayer_id, pull_date DESC")
past_prices <- dbGetQuery(con, "SELECT DISTINCT ON (tcgplayer_id) tcgplayer_id, market_price, pull_date FROM justtcg_prices WHERE pull_date <= CURRENT_DATE - INTERVAL '7 days' ORDER BY tcgplayer_id, pull_date DESC")
# 105 days (was 90): the forecast "replay" chart draws the real price under the
# last 10 weekly 30-day forecasts, the oldest of which started ~93 days ago.
hist_data <- dbGetQuery(con, "SELECT tcgplayer_id, pull_date, market_price FROM justtcg_prices WHERE pull_date >= CURRENT_DATE - INTERVAL '105 days'")
chronos_pred <- dbGetQuery(con, "SELECT card_id as tcgplayer_id, target_date, pred_price, conf_low, conf_high, run_id FROM chronos_predictions WHERE run_id = (SELECT MAX(run_id) FROM chronos_predictions)")
# NOTE: GRU forecasts are still generated & stored in `gru_predictions`, but are
# no longer surfaced on the front end (removed 2026-07 to avoid the confusing
# opposite-trend line vs. Chronos). Re-add the gru_pred query + forecast_flat
# branch below to restore it.
metrics_df <- tryCatch(dbGetQuery(con, "SELECT tcgplayer_id, samp_ent_30d, hurst_30d, cv_30d, skewness_30d FROM card_ts_metrics"), error = function(e) data.frame())
backtest_metrics <- tryCatch(dbGetQuery(con, "SELECT tcgplayer_id, model, horizon, mdape, naive_mdape, min_err, max_err, sample_size FROM model_backtest_metrics"), error = function(e) data.frame())
buy_signals <- tryCatch(dbGetQuery(con, "SELECT CAST(card_id AS INTEGER) AS tcgplayer_id, p_buy, p_hold, p_sell, call AS signal_call FROM buy_hold_sell_scores WHERE run_date = (SELECT MAX(run_date) FROM buy_hold_sell_scores)"), error = function(e) data.frame())
# SELECT *: since 2026-12-10 the row also carries the decision cutoffs, base rates,
# today's call counts and the cross-fitted track record (cut_*, base_*, n_*_today, tr_*).
signal_metrics <- tryCatch(dbGetQuery(con, "SELECT * FROM buy_hold_sell_metrics WHERE run_date = (SELECT MAX(run_date) FROM buy_hold_sell_metrics)") %>%
  mutate(across(where(~ inherits(.x, "Date")), as.character)), error = function(e) data.frame())

# --- 1.8.2 Forecast receipts: did past 30-day forecasts come true? ---
# For each of the last 10 weeks, the latest Chronos run whose 30-day target date
# has already passed. Its path (+7/+14/+21/+30 days) and 80% band at +30 come
# along so the explorer can redraw those old forecasts over the real price.
fc_receipts_raw <- tryCatch(dbGetQuery(con, "
  WITH runs AS (SELECT run_id, (MIN(target_date) - INTERVAL 1 DAY)::DATE AS run_date
                FROM chronos_predictions GROUP BY 1),
  lp   AS (SELECT MAX(pull_date)::DATE AS l FROM justtcg_prices),
  cand AS (SELECT r.run_id, r.run_date,
                  FLOOR(DATEDIFF('day', r.run_date, (SELECT l FROM lp) - INTERVAL 30 DAY) / 7) AS wk
           FROM runs r WHERE r.run_date + INTERVAL 30 DAY <= (SELECT l FROM lp)),
  pick AS (SELECT wk, arg_max(run_id, run_date) AS run_id, MAX(run_date) AS run_date
           FROM cand WHERE wk BETWEEN 0 AND 9 GROUP BY wk)
  SELECT CAST(c.card_id AS INTEGER) AS tcgplayer_id, p.run_date,
         DATEDIFF('day', p.run_date, c.target_date) AS d, c.pred_price, c.conf_low, c.conf_high
  FROM chronos_predictions c JOIN pick p USING (run_id)
  WHERE DATEDIFF('day', p.run_date, c.target_date) IN (7, 14, 21, 30)"),
  error = function(e) data.frame())

# --- 1.8.3 Direction calibration: how often did a forecast's lean come true? ---
# Strength of a forecast's lean = z = (30-day median move) / (spread of its 80%
# band, as a normal sigma). Every daily forecast from the last ~4 months whose
# 30-day date has passed is binned by z; each bin's realized up/down rates
# become the "confidence" shown next to today's arrow. Bin edges must match
# fc_zbin() below. (Recent window only: the spring bull run made "up" look easy.)
dir_calib <- tryCatch(dbGetQuery(con, "
  WITH runs AS (SELECT run_id, (MIN(target_date) - INTERVAL 1 DAY)::DATE AS run_date
                FROM chronos_predictions GROUP BY 1),
  lp AS (SELECT MAX(pull_date)::DATE AS l FROM justtcg_prices),
  f AS (SELECT c.card_id, r.run_date, c.pred_price, c.conf_low, c.conf_high
        FROM chronos_predictions c JOIN runs r USING (run_id)
        WHERE DATEDIFF('day', r.run_date, c.target_date) = 30
          AND r.run_date BETWEEN (SELECT l FROM lp) - INTERVAL 150 DAY AND (SELECT l FROM lp) - INTERVAL 30 DAY),
  j AS (SELECT f.*, o.market_price AS p0, a.market_price AS a30 FROM f
        JOIN justtcg_prices o ON o.tcgplayer_id::VARCHAR = f.card_id AND o.pull_date = f.run_date
        JOIN justtcg_prices a ON a.tcgplayer_id::VARCHAR = f.card_id AND a.pull_date = f.run_date + INTERVAL 30 DAY
        WHERE o.market_price > 0),
  z AS (SELECT (pred_price / p0 - 1) / GREATEST((conf_high - conf_low) / p0 / 2.563, 1e-4) AS z,
               a30 / p0 - 1 AS move, run_date FROM j)
  SELECT CASE WHEN z <= -1 THEN 1 WHEN z <= -0.5 THEN 2 WHEN z <= -0.2 THEN 3 WHEN z < 0.2 THEN 4
              WHEN z < 0.5 THEN 5 WHEN z < 1 THEN 6 ELSE 7 END AS bin,
         COUNT(*) AS n, AVG(CASE WHEN move > 0 THEN 1.0 ELSE 0.0 END) AS pct_up,
         AVG(CASE WHEN move < 0 THEN 1.0 ELSE 0.0 END) AS pct_down,
         MIN(run_date)::VARCHAR AS first, MAX(run_date)::VARCHAR AS last
  FROM z GROUP BY 1 ORDER BY 1"),
  error = function(e) data.frame())

# --- 1.9 Fetch Validated eBay Datasets (Extended Window to 40 Days) ---
# NOTE: auctions are intentionally retained here (no listing_type filter). The
# `is_auction` flag derived from listing_type EXCLUDES auctions from all
# price/median math while INCLUDING them in listing counts and supply volumes.
raw_ebay_sql <- tryCatch(dbGetQuery(con, "SELECT a.item_id::text AS item_id, a.price_val, a.listing_type, DATE(a.date_pulled) as date_pulled, l.id, l.grading_company, l.grade_val, l.card_language FROM lorcana_active_listings a INNER JOIN llm_listing_metadata l ON a.item_id::text = l.item_id WHERE l.is_valid IS TRUE AND a.price_val > 0 AND a.date_pulled >= CURRENT_DATE - INTERVAL '40 days' AND a.listing_title IS NOT NULL"), error = function(e) data.frame())
raw_ebay_titles <- tryCatch(dbGetQuery(con, "SELECT DISTINCT ON (a.item_id) a.item_id::text AS item_id, a.listing_title FROM lorcana_active_listings a INNER JOIN llm_listing_metadata l ON a.item_id::text = l.item_id WHERE l.is_valid IS TRUE AND a.price_val > 0 AND a.date_pulled >= CURRENT_DATE - INTERVAL '7 days' AND a.listing_title IS NOT NULL"), error = function(e) data.frame())

# --- 1.9.1 Listing label cleaning (exact R port of the former OJS logic) ---
# Verified 80/80 against the JS implementation evaluated in-browser (2026-07-19).
# JS \b word-boundaries are replaced with [A-Za-z0-9_] lookarounds because
# stringi's \b fails silently on this machine.
clean_listing_labels <- function(grading_company, grade_val) {
  raw_comp  <- str_trim(str_replace_all(coalesce(as.character(grading_company), "UNG"), "['\"]", ""))
  raw_grade <- str_trim(str_replace_all(coalesce(as.character(grade_val), "UNG"), "['\"]", ""))
  raw_comp[raw_comp == ""]   <- "UNG"
  raw_grade[raw_grade == ""] <- "UNG"
  raw_comp[str_detect(raw_comp, regex("^(NA|N/A|NONE|NULL|UNG|UNGRADED)$", ignore_case = TRUE))] <- "UNG"
  raw_grade[str_detect(raw_grade, regex("^(NA|N/A|NONE|NULL|UNG|UNGRADED)$", ignore_case = TRUE))] <- "UNG"
  num <- str_extract(raw_grade, regex("(?<![A-Za-z0-9_])([1-9](\\.[0-9]+)?|10(\\.0+)?)(?![A-Za-z0-9_])"))
  parsed <- suppressWarnings(as.numeric(num))
  clean_grade <- ifelse(!is.na(parsed) & raw_grade != "UNG" & parsed > 0 & parsed <= 10,
                        vapply(parsed, function(x) format(x, trim = TRUE, drop0trailing = TRUE, scientific = FALSE), ""),
                        "UNG")
  clean_grade[is.na(clean_grade)] <- "UNG"
  clean_comp <- ifelse(clean_grade == "UNG" | raw_comp == "UNG", "UNG", raw_comp)
  clean_grade <- ifelse(clean_comp == "UNG", "UNG", clean_grade)
  tibble(
    grading_company = clean_comp,
    grade_val = clean_grade,
    label = ifelse(clean_comp == "UNG", "Ungraded", paste(clean_comp, clean_grade)),
    psa_fractional = clean_comp == "PSA" & str_detect(clean_grade, fixed("."))
  )
}

dbDisconnect(con)

# --- 1.10 Shape Final Structs & Flatten Matrices ---
momentum <- latest_prices %>% inner_join(past_prices, by = "tcgplayer_id", suffix = c("_cur", "_past")) %>% mutate(pct = (market_price_cur - market_price_past)/market_price_past * 100, abs = market_price_cur - market_price_past) %>% left_join(master_dict, by = "tcgplayer_id") %>% drop_na(cardname)
if(nrow(momentum) > 0) {
  movers <- bind_rows(momentum %>% arrange(desc(pct)) %>% slice(1) %>% mutate(Category = "Top % Gainer"), momentum %>% arrange(pct) %>% slice(1) %>% mutate(Category = "Top % Loser"), momentum %>% arrange(desc(abs)) %>% slice(1) %>% mutate(Category = "Top $Gainer"), momentum %>% arrange(abs) %>% slice(1) %>% mutate(Category = "Top$ Loser"))
} else { movers <- data.frame() }

forecast_flat <- chronos_pred %>% mutate(tcgplayer_id = as.integer(tcgplayer_id)) %>% left_join(master_dict, by = "tcgplayer_id") %>% mutate(model = "Chronos") %>% select(cardname, date = target_date, model, price = pred_price, conf_low, conf_high, run_id) %>% mutate(date = as.character(date)) %>% drop_na(cardname)
hist_flat <- hist_data %>% left_join(master_dict, by = "tcgplayer_id") %>% select(cardname, date = pull_date, price = market_price) %>% mutate(date = as.character(date)) %>% drop_na(cardname)
if(nrow(metrics_df) > 0) metrics_df$tcgplayer_id <- as.integer(metrics_df$tcgplayer_id)
unified <- master_dict %>% left_join(latest_prices %>% rename(current_price = market_price), by="tcgplayer_id") %>% left_join(metrics_df, by="tcgplayer_id")
if (nrow(buy_signals) > 0) unified <- unified %>% left_join(buy_signals, by = "tcgplayer_id")

# --- 1.10.0 Forecast receipts -> per-card "Forecast Trust" ---------------------
# A past forecast is a HIT when its 30-day price landed within ±10% of what the
# card actually sold for on that day. Trust = hits out of the last (up to) 10
# weekly forecasts; a "no change" guess (today's price) is scored the same way
# so the dashboard can say whether the model beats doing nothing.
FC_HIT_BAND <- 0.10
fc_receipts <- data.frame(); forecast_track <- data.frame()
if (nrow(fc_receipts_raw) > 0 && nrow(hist_data) > 0) {
  px <- hist_data %>%
    transmute(tcgplayer_id = as.integer(tcgplayer_id), pdate = as.Date(pull_date), price = market_price) %>%
    distinct(tcgplayer_id, pdate, .keep_all = TRUE)
  asof_price <- function(ids, dates) {   # last price on/before each date (<= 3 days stale)
    tibble(tcgplayer_id = ids, date = dates) %>%
      left_join(px, by = join_by(tcgplayer_id, closest(date >= pdate))) %>%
      mutate(price = if_else(as.integer(date - pdate) <= 3, price, NA_real_)) %>% pull(price)
  }
  fc_receipts <- fc_receipts_raw %>%
    mutate(run_date = as.Date(run_date), d = as.integer(d)) %>%
    group_by(tcgplayer_id, run_date) %>%
    summarise(p7 = pred_price[d == 7][1], p14 = pred_price[d == 14][1], p21 = pred_price[d == 21][1],
              p30 = pred_price[d == 30][1], lo = conf_low[d == 30][1], hi = conf_high[d == 30][1],
              .groups = "drop") %>%
    filter(!is.na(p30)) %>%
    mutate(p0 = asof_price(tcgplayer_id, run_date), a30 = asof_price(tcgplayer_id, run_date + 30)) %>%
    filter(!is.na(p0), !is.na(a30), a30 > 0) %>%
    mutate(err = round(p30 / a30 - 1, 4), hit = abs(err) <= FC_HIT_BAND,
           naive_hit = abs(p0 / a30 - 1) <= FC_HIT_BAND,
           across(c(p0, p7, p14, p21, p30, lo, hi, a30), ~ round(.x, 2)),
           run_date = as.character(run_date)) %>%
    arrange(tcgplayer_id, run_date)
  # Direction receipts: only forecasts whose card then moved 5%+ count ("when it
  # mattered, did the forecast point the right way?"); tiny moves are noise.
  fc_receipts <- fc_receipts %>%
    mutate(moved = abs(a30 / p0 - 1) > 0.05,
           dir_right = if_else(moved, sign(p30 - p0) == sign(a30 - p0), NA))
  fc_trust <- fc_receipts %>% group_by(tcgplayer_id) %>%
    summarise(trust_n = n(), trust_hits = sum(hit), trust_naive_hits = sum(naive_hit),
              trust_typ_miss = round(median(abs(err)), 4),
              dir_n = sum(moved), dir_hits = sum(dir_right, na.rm = TRUE), .groups = "drop")
  unified <- unified %>% left_join(fc_trust, by = "tcgplayer_id")
  forecast_track <- fc_receipts %>%
    summarise(n = n(), hit_rate = round(mean(hit), 4), naive_hit_rate = round(mean(naive_hit), 4),
              typ_miss = round(median(abs(err)), 4), weeks = n_distinct(run_date),
              dir_n = sum(moved), dir_rate = round(mean(dir_right, na.rm = TRUE), 4),
              first = min(run_date), last = max(run_date))
  fc_receipts <- fc_receipts %>% select(-naive_hit, -moved, -dir_right)
}

# --- 1.10.0b Today's forecast as an arrow + calibrated confidence -------------
# fc_dir: "up"/"down"/"flat"; fc_strength: 2 = Likely (|z| >= 0.5), 1 = Leaning;
# fc_conf: share of recent forecasts with a lean this strong (same z bin) that
# came true. Flat forecasts carry no confidence. Thin bins borrow the next-inner bin.
fc_zbin <- function(z) cut(z, c(-Inf, -1, -0.5, -0.2, 0.2, 0.5, 1, Inf),
                          labels = FALSE, right = TRUE)
fc_outlook <- chronos_pred %>%
  mutate(tcgplayer_id = as.integer(tcgplayer_id), target_date = as.Date(target_date)) %>%
  group_by(tcgplayer_id) %>% slice_max(target_date, n = 1, with_ties = FALSE) %>% ungroup() %>%
  inner_join(latest_prices %>% transmute(tcgplayer_id = as.integer(tcgplayer_id), cur = market_price),
             by = "tcgplayer_id") %>%
  filter(cur > 0, !is.na(pred_price), !is.na(conf_low), !is.na(conf_high)) %>%
  mutate(fc_move = pred_price / cur - 1,
         fc_z = fc_move / pmax((conf_high - conf_low) / cur / 2.563, 1e-4),
         fc_dir = case_when(fc_z <= -0.2 ~ "down", fc_z >= 0.2 ~ "up", TRUE ~ "flat"),
         fc_strength = if_else(abs(fc_z) >= 0.5, 2L, if_else(fc_dir == "flat", 0L, 1L)),
         bin = fc_zbin(fc_z))
if (nrow(dir_calib) > 0) {
  cal <- dir_calib %>% mutate(bin = as.integer(bin))
  inner <- c(`1` = 2, `2` = 3, `3` = 3, `4` = 4, `5` = 5, `6` = 5, `7` = 6)  # fall back toward the centre
  rate_for <- function(b, dir) {
    for (k in seq_len(3)) {
      row <- cal[cal$bin == b, ]
      if (nrow(row) && row$n >= 150) return(if (dir == "up") row$pct_up else row$pct_down)
      b <- inner[[as.character(b)]]
    }
    NA_real_
  }
  fc_outlook <- fc_outlook %>%
    mutate(fc_conf = map2_dbl(bin, fc_dir, ~ if (.y == "flat") NA_real_ else rate_for(.x, .y)))
} else {
  fc_outlook <- fc_outlook %>% mutate(fc_conf = NA_real_)
}
unified <- unified %>%
  left_join(fc_outlook %>% transmute(tcgplayer_id, fc_move = round(fc_move, 4), fc_z = round(fc_z, 3),
                                     fc_dir, fc_strength, fc_conf = round(fc_conf, 3)),
            by = "tcgplayer_id")

# --- 1.10.1 Anchor gap (hype gauge) ---
# Latest per-card deviation of the eBay ask premium from that card's own norm,
# computed leakage-safe in pipeline/preprocessing/chronos_data_processing.R and
# committed daily as data/chronos_ready_prices.csv. Positive = asks running hot.
anchor_gaps <- tryCatch(
  read_csv("data/chronos_ready_prices.csv", show_col_types = FALSE) %>%
    mutate(tcgplayer_id = as.integer(card_id)) %>%
    group_by(tcgplayer_id) %>% slice_max(date, n = 1, with_ties = FALSE) %>% ungroup() %>%
    select(tcgplayer_id, anchor_gap),
  error = function(e) data.frame())
if (nrow(anchor_gaps) > 0) unified <- unified %>% left_join(anchor_gaps, by = "tcgplayer_id")

# --- 1.11 Aggregate eBay listings for the front end -------------------------
# Replaces the former raw ojs_ebay feed (~200k rows / 32 MB embedded in the
# page) with compact pre-aggregated structures (~2-3 MB). The OJS keeps its
# exact median math by exploding per-day price arrays client-side; only the
# cross-date UNIQUE-listing counts (which need item identity) are precomputed
# here. Duplicate same-day rows are kept inside the price arrays (medians see
# them, exactly as before); `u` counts distinct item_ids per group per day.
if (nrow(raw_ebay_sql) > 0) {
  ebay_clean <- raw_ebay_sql %>%
    mutate(id = as.character(id)) %>%
    inner_join(master_dict %>% select(id, cardname), by = "id") %>%
    bind_cols(clean_listing_labels(.$grading_company, .$grade_val) %>%
                select(-grading_company, -grade_val)) %>%
    mutate(
      card_language = replace_na(as.character(card_language), "English"),
      date_pulled = as.character(date_pulled),
      clean_price = round(as.numeric(price_val), 2),
      item_id = as.character(item_id),
      is_auction = str_detect(replace_na(as.character(listing_type), ""), regex("AUCTION", ignore_case = TRUE))
    ) %>%
    # same row-drop the OJS applied: fractional PSA grades are suspect listings
    filter(!psa_fractional, !is.na(clean_price), clean_price > 0)

  # dimension dictionaries (0-based indexes for direct JS array access)
  dim_cards  <- sort(unique(ebay_clean$cardname))
  dim_dates  <- sort(unique(ebay_clean$date_pulled))
  dim_labels <- sort(unique(ebay_clean$label))
  dim_langs  <- sort(unique(ebay_clean$card_language))
  ebay_dims <- list(cards = I(dim_cards), dates = I(dim_dates),
                    labels = I(dim_labels), langs = I(dim_langs))

  # per (card x day x label x auction-flag x language): all prices (dupes kept,
  # exactly as the old raw feed fed the median math)
  ebay_daily <- ebay_clean %>%
    group_by(cardname, date_pulled, label, is_auction, card_language) %>%
    summarise(
      p = paste(vapply(clean_price, function(x) format(x, trim = TRUE, drop0trailing = TRUE, scientific = FALSE), ""), collapse = "|"),
      .groups = "drop") %>%
    transmute(
      ci = match(cardname, dim_cards) - 1L, di = match(date_pulled, dim_dates) - 1L,
      li = match(label, dim_labels) - 1L, gi = match(card_language, dim_langs) - 1L,
      a = as.integer(is_auction), p = p)

  # per (card x day): TRUE unique listing count (item-identity dedup across all
  # labels/languages/listing-types — an item can double-list under two
  # listing_types the same day, so this can't be summed from group rows).
  ebay_card_days <- ebay_clean %>%
    group_by(cardname, date_pulled) %>%
    summarise(n = n_distinct(item_id), .groups = "drop") %>%
    transmute(ci = match(cardname, dim_cards) - 1L,
              di = match(date_pulled, dim_dates) - 1L, n = as.integer(n))

  # per card: unique listings in the 7 days ending at the card's latest pull
  # (all grades, auctions included) — the master table's "eBay 7D Vol".
  ebay_counts <- ebay_clean %>%
    mutate(d = as.Date(date_pulled)) %>%
    group_by(cardname) %>%
    summarise(n7 = n_distinct(item_id[d >= max(d) - 7]), .groups = "drop") %>%
    transmute(ci = match(cardname, dim_cards) - 1L, n7 = as.integer(n7))

  # per (card x language x label x auction-flag): that group's latest-day item
  # rows, for the "today's listings" tables. The modal computes its own scoped
  # latest date from these, reproducing the old full-data behaviour exactly.
  title_lookup <- if (nrow(raw_ebay_titles) > 0) {
    raw_ebay_titles %>% mutate(item_id = as.character(item_id))
  } else { data.frame(item_id = character(), listing_title = character()) }
  ebay_today <- ebay_clean %>%
    group_by(cardname, card_language, label, is_auction) %>%
    filter(date_pulled == max(date_pulled)) %>% ungroup() %>%
    left_join(title_lookup, by = "item_id") %>%
    mutate(listing_title = replace_na(as.character(listing_title), "Unknown Title")) %>%
    transmute(
      ci = match(cardname, dim_cards) - 1L, di = match(date_pulled, dim_dates) - 1L,
      li = match(label, dim_labels) - 1L, gi = match(card_language, dim_langs) - 1L,
      a = as.integer(is_auction), item_id = item_id,
      price = clean_price, title = listing_title)
} else {
  ebay_dims <- list(cards = I(character()), dates = I(character()),
                    labels = I(character()), langs = I(character()))
  ebay_daily <- data.frame(ci = integer(), di = integer(), li = integer(),
                           gi = integer(), a = integer(), p = character())
  ebay_card_days <- data.frame(ci = integer(), di = integer(), n = integer())
  ebay_counts <- data.frame(ci = integer(), n7 = integer())
  ebay_today <- data.frame(ci = integer(), di = integer(), li = integer(), gi = integer(),
                           a = integer(), item_id = character(), price = numeric(), title = character())
}
