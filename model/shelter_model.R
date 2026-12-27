# toronto shelters: did the same programs get less full in 2025?
# method: beta-binomial mixed model
# input: model/program_month.csv (from section 7 of shelter_analysis_24_25.sql)
# output: tables in model/results, charts in model/figures


# section 1: setup
# run once if a package is missing
# install.packages(c("glmmTMB", "DHARMa", "dplyr", "ggplot2", "ggrepel"))
library(glmmTMB)
library(DHARMa)
library(dplyr)
library(ggplot2)
library(ggrepel)

# bootstrap = 200 refits, about 30 minutes
# false uses the saved model/results/bootstrap.csv
run_bootstrap <- FALSE


# section 2: load
# one row = one program in one month
pm <- read.csv("model/program_month.csv") |>
  mutate(
    year = factor(occupancy_year),
    month = factor(occupancy_month),
    # radix sort: same program order on any computer, so results repeat
    program = factor(program_name, levels = sort(unique(program_name), method = "radix")),
    sector = factor(sector),
    service_type = relevel(factor(overnight_service_type), ref = "Shelter"),
    nights_not_full = nights_open - nights_full
  )

# should match q1 in sql: 2024 = 98.4 and 83.6, 2025 = 96.1 and 73.7
pm |>
  group_by(year) |>
  summarise(
    program_days = sum(nights_open),
    avg_occupancy_rate = weighted.mean(avg_occupancy_rate, nights_open),
    pct_nights_at_capacity = 100 * sum(nights_full) / sum(nights_open)
  ) |>
  as.data.frame() |>
  print()


# section 3: split the raw change
# same programs = each program's own change, weighted by average share of program days
# program mix = the rest: programs opening, closing, or changing days open
# same as q9 in sql, plus 95% intervals
program_year <- pm |>
  group_by(program) |>
  summarise(
    days_2024 = sum(nights_open[year == "2024"]),
    days_2025 = sum(nights_open[year == "2025"]),
    rate_2024 = sum((nights_open * avg_occupancy_rate)[year == "2024"]) / days_2024,
    rate_2025 = sum((nights_open * avg_occupancy_rate)[year == "2025"]) / days_2025,
    full_2024 = 100 * sum(nights_full[year == "2024"]) / days_2024,
    full_2025 = 100 * sum(nights_full[year == "2025"]) / days_2025
  )

split_change <- function(data, value_2024, value_2025, weights = "average") {
  share_2024 <- data$days_2024 / sum(data$days_2024)
  share_2025 <- data$days_2025 / sum(data$days_2025)
  weight <- switch(weights,
    "average" = (share_2024 + share_2025) / 2,
    "2024 only" = share_2024,
    "2025 only" = share_2025
  )
  before <- data[[value_2024]]
  after <- data[[value_2025]]
  # one-year programs have no change, so na.rm counts them in the mix
  total <- sum(share_2025 * after, na.rm = TRUE) - sum(share_2024 * before, na.rm = TRUE)
  same <- sum(weight * (after - before), na.rm = TRUE)
  c(total_change = total, same_programs = same, program_mix = total - same,
    pct_from_mix = 100 * (total - same) / total)
}

# a program's months are related, so resample whole programs
split_with_interval <- function(label, value_2024, value_2025) {
  estimate <- split_change(program_year, value_2024, value_2025)
  set.seed(2025)
  draws <- replicate(4000, {
    rows <- sample(nrow(program_year), replace = TRUE)
    split_change(program_year[rows, ], value_2024, value_2025)
  })
  data.frame(
    measure = label,
    t(round(estimate, 2)),
    same_programs_low = round(quantile(draws["same_programs", ], 0.025), 2),
    same_programs_high = round(quantile(draws["same_programs", ], 0.975), 2),
    pct_from_mix_low = round(quantile(draws["pct_from_mix", ], 0.025), 0),
    pct_from_mix_high = round(quantile(draws["pct_from_mix", ], 0.975), 0),
    # split depends on weights, so also show each year's weights alone
    pct_from_mix_2024_weights = round(split_change(program_year, value_2024, value_2025, "2024 only")[["pct_from_mix"]], 0),
    pct_from_mix_2025_weights = round(split_change(program_year, value_2024, value_2025, "2025 only")[["pct_from_mix"]], 0),
    row.names = NULL
  )
}

headline_split <- rbind(
  split_with_interval("average occupancy rate", "rate_2024", "rate_2025"),
  split_with_interval("share of nights at capacity", "full_2024", "full_2025")
)
print(headline_split)
write.csv(headline_split, "model/results/headline_split.csv", row.names = FALSE)


# section 4: fit the model
# outcome: full nights out of open nights, per program and month
# betabinomial: full nights come in runs, so they vary more
# (1 + year | program): each program has its own start and 2025 change
fit <- glmmTMB(
  cbind(nights_full, nights_not_full) ~ year + month + sector + service_type + (1 + year | program),
  family = betabinomial, data = pm
)
print(summary(fit))

# year effect as odds ratio: 1 = no change, 0.5 = odds halved
year_effect <- function(model, version) {
  est <- summary(model)$coefficients$cond["year2025", ]
  data.frame(
    version = version,
    odds_ratio = round(exp(est[["Estimate"]]), 2),
    low = round(exp(est[["Estimate"]] - 1.96 * est[["Std. Error"]]), 2),
    high = round(exp(est[["Estimate"]] + 1.96 * est[["Std. Error"]]), 2),
    aic = round(AIC(model))
  )
}


# section 5: robustness checks
# a. every night independent, no year slope: interval far too narrow
fit_plain <- glmmTMB(
  cbind(nights_full, nights_not_full) ~ year + month + sector + service_type + (1 | program),
  family = binomial, data = pm
)

# b. only programs open both years
both_years <- program_year$program[program_year$days_2024 > 0 & program_year$days_2025 > 0]
fit_both <- update(fit, data = droplevels(filter(pm, program %in% both_years)))

# c. drop winter programs and overflow space
overflow <- c("Alternative Space Protocol", "Top Bunk Contingency Space", "Warming Centre", "Surge site")
fit_regular <- update(fit, data = droplevels(filter(
  pm, program_area != "Winter Programs", !overnight_service_type %in% overflow
)))

# d. join three programs likely renamed or moved on jan 1, 2025
renamed <- c(
  "545 Lakeshore Blvd W. Men Respite Program Lower Level" = "545 Lakeshore Blvd W. Men - Lower Level",
  "YMCA House-Vanauley" = "YMCA House - Wagner Green",
  "TSSS Scarborough Hotel 3 - Family Program" = "Kingston Residence SWS-Family Program"
)
pm_joined <- pm |>
  mutate(program = factor(ifelse(program_name %in% names(renamed), renamed[program_name], program_name)))
fit_joined <- update(fit, data = pm_joined)

# e. refit on 200 resamples of whole programs
rows_by_program <- split(pm, pm$program)
bootstrap_once <- function(seed) {
  set.seed(seed)
  picked <- sample(names(rows_by_program), replace = TRUE)
  resample <- lapply(seq_along(picked), function(i) transform(rows_by_program[[picked[i]]], program = i))
  resample <- droplevels(bind_rows(resample))
  resample$program <- factor(resample$program)
  # skip standard errors to save time
  refit <- suppressWarnings(suppressMessages(update(fit, data = resample, se = FALSE)))
  data.frame(
    seed = seed,
    odds_ratio = exp(fixef(refit)$cond[["year2025"]]),
    converged = refit$fit$convergence == 0
  )
}
if (run_bootstrap) {
  bootstrap <- bind_rows(lapply(1:200, bootstrap_once))
  write.csv(bootstrap, "model/results/bootstrap.csv", row.names = FALSE)
}
bootstrap <- filter(read.csv("model/results/bootstrap.csv"), converged)

model_checks <- rbind(
  year_effect(fit, "main model"),
  year_effect(fit_both, "only programs that ran in both years"),
  year_effect(fit_regular, "no winter programs or overflow space"),
  year_effect(fit_joined, "three likely renamed programs joined"),
  data.frame(
    version = paste("main model refit on", nrow(bootstrap), "resamples of whole programs"),
    odds_ratio = round(median(bootstrap$odds_ratio), 2),
    low = round(quantile(bootstrap$odds_ratio, 0.025, names = FALSE), 2),
    high = round(quantile(bootstrap$odds_ratio, 0.975, names = FALSE), 2),
    aic = NA
  ),
  year_effect(fit_plain, "plain binomial, every night independent")
)
print(model_checks)
write.csv(model_checks, "model/results/model_checks.csv", row.names = FALSE)

# dharma compares simulated and real spread: near 1 is good
dispersion_ratio <- function(model) {
  testDispersion(simulateResiduals(model, n = 500, seed = 1), plot = FALSE)$statistic[[1]]
}
cat("dispersion ratio, main model:    ", round(dispersion_ratio(fit), 2), "\n")
cat("dispersion ratio, plain binomial:", round(dispersion_ratio(fit_plain), 2), "\n")


# section 6: change per program
# program change = average change + its own adjustment
# small or short programs are pulled to the average, to avoid lucky extremes
# intervals are approximate
program_changes <- as.data.frame(ranef(fit)) |>
  filter(term == "year2025", grp %in% both_years) |>
  transmute(
    program = as.character(grp),
    log_odds = fixef(fit)$cond[["year2025"]] + condval,
    odds_ratio = exp(log_odds),
    low = exp(log_odds - 1.96 * condsd),
    high = exp(log_odds + 1.96 * condsd),
    result = case_when(
      high < 1 ~ "Full less often",
      low > 1 ~ "Full more often",
      TRUE ~ "No clear change"
    )
  ) |>
  left_join(mutate(program_year, program = as.character(program)), by = "program") |>
  arrange(odds_ratio)
print(table(program_changes$result))

program_changes |>
  transmute(
    program, result,
    odds_ratio = round(odds_ratio, 3), low = round(low, 3), high = round(high, 3),
    pct_nights_full_2024 = round(full_2024, 1), pct_nights_full_2025 = round(full_2025, 1),
    days_2024, days_2025
  ) |>
  write.csv("model/results/program_changes.csv", row.names = FALSE)


# section 7: charts
ink <- "#14181f"
gray_text <- "#5b6573"
blue <- "#006a94"
gray <- "#a9b3bf"
rust <- "#b3441f"

chart_theme <- theme_minimal(base_size = 12) +
  theme(
    plot.title = element_text(face = "bold", size = 14.5, colour = ink),
    plot.subtitle = element_text(colour = gray_text, size = 11, margin = margin(b = 6)),
    plot.caption = element_text(colour = gray_text, size = 9, hjust = 0, margin = margin(t = 12)),
    plot.title.position = "plot",
    plot.caption.position = "plot",
    plot.margin = margin(16, 20, 12, 16),
    panel.grid.minor = element_blank(),
    axis.title = element_text(colour = gray_text, size = 10),
    axis.text = element_text(colour = gray_text),
    legend.position = "top",
    legend.location = "plot",
    legend.justification = "left",
    legend.box.spacing = unit(6, "pt"),
    legend.title = element_blank(),
    legend.text = element_text(colour = ink, size = 10.5)
  )
source_note <- "Data: City of Toronto Open Data, 2024 and 2025."

# chart 1: how much of each drop was the same programs
split_long <- rbind(
  data.frame(measure = headline_split$measure, part = "Same programs",
             points = headline_split$same_programs, pct = 100 - headline_split$pct_from_mix),
  data.frame(measure = headline_split$measure, part = "Change in which programs were running",
             points = headline_split$program_mix, pct = headline_split$pct_from_mix)
)
split_long$part <- factor(split_long$part, levels = c("Change in which programs were running", "Same programs"))
split_long$row <- factor(
  split_long$measure,
  levels = c("share of nights at capacity", "average occupancy rate"),
  labels = c(
    sprintf("Nights at capacity\ndown %.2f points", -headline_split$total_change[2]),
    sprintf("Average occupancy\ndown %.2f points", -headline_split$total_change[1])
  )
)
split_long$label <- sprintf("%.0f%%  (%.2f points)", split_long$pct, -split_long$points)

chart_split <- ggplot(split_long, aes(pct, row, fill = part)) +
  geom_col(width = 0.42, colour = "white", linewidth = 0.8) +
  geom_text(aes(label = label, colour = part), position = position_stack(vjust = 0.5), size = 3.7) +
  scale_fill_manual(values = c("Same programs" = blue, "Change in which programs were running" = gray),
                    breaks = c("Same programs", "Change in which programs were running")) +
  scale_colour_manual(values = c("Same programs" = "white", "Change in which programs were running" = ink), guide = "none") +
  scale_x_continuous(expand = c(0, 0)) +
  scale_y_discrete(expand = expansion(add = 0.4)) +
  labs(
    title = "Most of the drop in average occupancy came from which programs were running",
    subtitle = "Share of each 2024 to 2025 drop. Nights at capacity fell mostly inside the same programs.",
    x = NULL, y = NULL, caption = source_note
  ) +
  chart_theme +
  theme(panel.grid = element_blank(), axis.text.x = element_blank(),
        axis.text.y = element_text(size = 11, colour = ink, hjust = 0))
ggsave("model/figures/headline_split.png", chart_split, width = 9, height = 3.6, dpi = 200, bg = "white")

# chart 2: programs open both years, ranked by change
ranked <- program_changes |>
  mutate(rank = row_number(), short = sub(" & Managed Alcohol Program", "", program))
counts <- table(ranked$result)

chart_programs <- ggplot(ranked, aes(odds_ratio, rank, colour = result)) +
  geom_vline(xintercept = 1, colour = gray_text, linewidth = 0.4) +
  geom_linerange(aes(xmin = low, xmax = high), linewidth = 0.5, alpha = 0.55) +
  geom_point(size = 1.7) +
  # label the five biggest falls and all clear rises
  geom_text_repel(data = filter(ranked, rank <= 5), aes(x = high, label = short),
                  xlim = c(log10(1.3), NA), direction = "y", hjust = 0, size = 3.3,
                  colour = ink, segment.colour = gray, segment.size = 0.3, seed = 1) +
  geom_text_repel(data = filter(ranked, result == "Full more often"), aes(x = low, label = short),
                  xlim = c(NA, log10(0.8)), ylim = c(-nrow(ranked) - 14, -nrow(ranked) - 2),
                  direction = "y", hjust = 1, size = 3.3,
                  colour = ink, segment.colour = gray, segment.size = 0.3, seed = 1) +
  scale_colour_manual(values = c("Full less often" = blue, "No clear change" = gray, "Full more often" = rust),
                      breaks = c("Full less often", "No clear change", "Full more often")) +
  scale_x_log10(breaks = c(1 / 64, 1 / 16, 1 / 4, 1, 4),
                labels = c("1/64", "1/16", "1/4", "no change", "4x")) +
  scale_y_reverse(expand = expansion(add = c(14, 3))) +
  labs(
    title = sprintf("%d of %d programs were clearly full less often in 2025",
                    counts[["Full less often"]], nrow(ranked)),
    subtitle = sprintf("%d were clearly full more often. Each dot is one program that ran in both years, with a 95%% interval.",
                       counts[["Full more often"]]),
    x = "Odds of being full on a given night, 2025 compared with 2024", y = NULL,
    caption = paste(source_note, "Estimates from the beta-binomial mixed model.",
                    "\nA fall can mean that a program was winding down, not that fewer people needed it.")
  ) +
  chart_theme +
  theme(panel.grid.major.y = element_blank(), axis.text.y = element_blank())
ggsave("model/figures/program_changes.png", chart_programs, width = 9, height = 9, dpi = 200, bg = "white")

# chart 3: model vs actual
by_month <- pm |>
  mutate(predicted = predict(fit, type = "response")) |>
  group_by(occupancy_year, occupancy_month) |>
  summarise(
    Actual = 100 * sum(nights_full) / sum(nights_open),
    Model = 100 * weighted.mean(predicted, nights_open),
    .groups = "drop"
  ) |>
  mutate(date = as.Date(sprintf("%d-%02d-01", occupancy_year, occupancy_month)))
cat("average gap, model minus actual:", round(mean(by_month$Model - by_month$Actual), 1), "points\n")

check_long <- rbind(
  data.frame(date = by_month$date, pct = by_month$Actual, line = "Actual"),
  data.frame(date = by_month$date, pct = by_month$Model, line = "Model")
)
chart_check <- ggplot(check_long, aes(date, pct, colour = line)) +
  geom_line(linewidth = 0.9) +
  geom_point(size = 1.8) +
  scale_colour_manual(values = c(Actual = blue, Model = rust)) +
  scale_x_date(date_breaks = "3 months", date_labels = "%b %Y", expand = expansion(mult = c(0.02, 0.03))) +
  scale_y_continuous(limits = c(55, 95), breaks = seq(60, 90, 10), labels = function(v) paste0(v, "%")) +
  labs(
    title = "The model follows the monthly pattern but sits about 2 points low",
    subtitle = "Share of nights at capacity, all programs. The axis runs from 55% to 95%.",
    x = NULL, y = NULL, caption = source_note
  ) +
  chart_theme +
  theme(panel.grid.major.x = element_blank())
ggsave("model/figures/model_check.png", chart_check, width = 9, height = 4.6, dpi = 200, bg = "white")

cat("done. tables are in model/results and charts are in model/figures.\n")

# ai disclosure: claude opus 4.8 was used to for R coding support, fixing syntax and bugs.
