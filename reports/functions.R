# Helper functions for Quarto reports.
# Source in the setup chunk, after loading the tidyverse:
#   source(here("core-scripts/reports/functions.R"))

# Packages
library(DT)
library(gt)
library(kableExtra)

# ---- Number formatting -------------------------------------------------------

# Format integers with a thousands separator, e.g. 2481853 -> "2,481,853"
fmt_int <- function(x) {
  scales::comma(x, accuracy = 1)
}

# Format fractions as percentages, e.g. 0.0123 -> "1.2%"
fmt_pct <- function(x, digits = 1) {
  scales::percent(x, accuracy = 10^-digits)
}

# Format sequence lengths in bp with a unit, e.g. 1234567 -> "1.23 Mb".
# unit = "auto" picks the largest unit with a value of at least 1 for each
# element; a fixed unit (e.g., "Mb") keeps values in a table column comparable
fmt_bp <- function(x, unit = c("auto", "bp", "kb", "Mb", "Gb"), digits = 2) {
  unit <- match.arg(unit)
  unit_sizes <- c(bp = 1, kb = 1e3, Mb = 1e6, Gb = 1e9)

  if (unit == "auto") {
    # Index of the largest unit <= |x|; values below 1 bp use "bp"
    unit_idx <- pmax(1, findInterval(abs(x), unit_sizes))
    units <- names(unit_sizes)[unit_idx]
  } else {
    units <- rep(unit, length(x))
  }

  values <- x / unit_sizes[units]
  out <- ifelse(
    units == "bp",
    paste(fmt_int(values), "bp"),
    paste(
      formatC(values, format = "f", digits = digits, big.mark = ","),
      units
    )
  )
  out[is.na(x)] <- NA_character_
  out
}

# ---- ggplot2 helpers ---------------------------------------------------------

# y-axis that starts at exactly 0, with some space above the highest value
scale_y_zero <- function(top_expand = 0.05, ...) {
  ggplot2::scale_y_continuous(
    limits = c(0, NA),
    expand = ggplot2::expansion(mult = c(0, top_expand)),
    ...
  )
}

# Minimal theme for presentation plots: no minor gridlines, and major
# gridlines only perpendicular to the axis given by `grid` ("y" = horizontal
# lines, "x" = vertical lines, "none" = no gridlines)
theme_stylish <- function(grid = c("y", "x", "none"), base_size = 13) {
  grid <- match.arg(grid)
  blank <- ggplot2::element_blank()

  thm <- ggplot2::theme_minimal(base_size = base_size) +
    ggplot2::theme(panel.grid.minor = blank)
  if (grid != "x") {
    thm <- thm + ggplot2::theme(panel.grid.major.x = blank)
  }
  if (grid != "y") {
    thm <- thm + ggplot2::theme(panel.grid.major.y = blank)
  }
  thm
}

# ---- Tables ------------------------------------------------------------------

# Find numeric columns where all (non-missing) values are whole numbers
whole_num_cols <- function(df) {
  is_whole <- vapply(
    df,
    function(col) is.numeric(col) && all(is.na(col) | col == round(col)),
    logical(1)
  )
  names(df)[is_whole]
}

# Find numeric columns with at least one non-whole value
decimal_cols <- function(df) {
  is_num <- vapply(df, is.numeric, logical(1))
  setdiff(names(df)[is_num], whole_num_cols(df))
}

# Make an interactive table with export buttons.
# Font size of the table and its controls is set in reports.css
make_dt <- function(
  df,
  name = "table", # File name (without extension) for CSV/Excel exports
  caption = NULL, # Prefer the `tbl-cap` chunk option, which can be cross-referenced
  simple_mode = FALSE, # TRUE: no paging and no filters, for short tables
  filter = NULL, # "top", "bottom", or "none"; default depends on simple_mode
  paging = NULL, # TRUE/FALSE; default depends on simple_mode
  page_length = 10,
  int_cols = "auto", # Columns to format with a thousands separator
  signif_cols = "auto", # Columns to round to `signif_digits` significant digits
  signif_digits = 3,
  center = TRUE, # Center all columns
  escape = TRUE # Escape HTML; e.g. -2 renders HTML in column 2 (incl. its name)
) {
  if (is.null(filter)) {
    filter <- if (simple_mode) "none" else "top"
  }
  if (is.null(paging)) {
    paging <- !simple_mode
  }
  # B = buttons, l = page length menu, f = search box, r = processing
  # indicator, t = table, i = table info, p = pagination
  dom <- if (simple_mode) "Bt" else "Blfrtip"

  # Default: whole-number columns get a thousands separator, other numeric
  # columns are rounded to significant digits
  if (identical(int_cols, "auto")) {
    int_cols <- whole_num_cols(df)
  }
  if (identical(signif_cols, "auto")) {
    signif_cols <- decimal_cols(df)
  }

  # Name the exported files after the table, not the page title
  buttons <- list(
    "copy",
    list(extend = "csv", filename = name),
    list(extend = "excel", filename = name)
  )

  column_defs <- list()
  if (center) {
    column_defs <- list(list(className = "dt-center", targets = "_all"))
  }

  if (!is.null(caption)) {
    caption <- htmltools::tags$caption(caption)
  }

  dt <- datatable(
    df,
    rownames = FALSE,
    filter = filter,
    class = "compact row-border stripe hover nowrap",
    extensions = "Buttons",
    caption = caption,
    escape = escape,
    options = list(
      scrollX = TRUE,
      paging = paging,
      pageLength = page_length,
      autoWidth = TRUE,
      dom = dom,
      buttons = buttons,
      columnDefs = column_defs
    )
  )

  if (length(int_cols) > 0) {
    dt <- formatRound(dt, int_cols, digits = 0, mark = ",")
  }
  if (length(signif_cols) > 0) {
    dt <- formatSignif(dt, signif_cols, digits = signif_digits)
  }

  dt
}

# Make a static table with gt: whole-number columns get a thousands
# separator, other numeric columns are rounded to `signif_digits`
# significant digits, missing values are shown as an em dash.
# Row striping comes from reports.css, so isn't added here
make_gt <- function(df, signif_digits = 3) {
  int_cols <- whole_num_cols(df)
  signif_cols <- decimal_cols(df)

  df |>
    gt() |>
    fmt_integer(columns = all_of(int_cols)) |>
    fmt_number(columns = all_of(signif_cols), n_sigfig = signif_digits) |>
    sub_missing() |>
    opt_table_font(stack = "system-ui") |>
    tab_options(
      table.font.size = pct(95),
      column_labels.font.weight = "600",
      data_row.padding = px(4),
      heading.align = "left"
    )
}

# Make a basic table with kable, with a thousands separator for numbers.
# Use escape = FALSE to render HTML in column names and cells
make_kable <- function(df, escape = TRUE) {
  df |>
    # format = "html": without it, kable_styling() re-creates the table
    # from Markdown and escapes the HTML again
    kable(format = "html", format.args = list(big.mark = ","), escape = escape) |>
    kable_styling(full_width = FALSE)
}

# Embed a data frame in the HTML as a downloadable TSV file,
# so collaborators can get the data from the report itself
embed_table <- function(df, name, text = NULL) {
  if (is.null(text)) {
    text <- paste0("Download ", name, ".tsv")
  }
  tsv_file <- file.path(tempdir(), paste0(name, ".tsv"))
  readr::write_tsv(df, tsv_file, na = "")
  xfun::embed_file(tsv_file, name = basename(tsv_file), text = text)
}
