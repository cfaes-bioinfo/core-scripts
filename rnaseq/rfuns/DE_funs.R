# Packages
if (!"janitor" %in% installed.packages()) install.packages("janitor")
if (!"tidyverse" %in% installed.packages()) install.packages("tidyverse")

# Extract DE results from a DESeq2 object
# To specify the contrast, either use:
# (1) 'fct=' and 'comp='  (preferred)
# (2) 'contrasts='        (useful for interaction effects)
extract_DE <- function(
    dds,                    # DESeq2 object
    fct = NULL,             # Focal factor (column in metadata that contains the levels specified in 'comp=')
    comp = NULL,            # Vector of 2 with focal levels of factor 'fac' (use together with 'fct=')
    contrasts = NULL,       # Vector of 1 or more contrasts as e.g. listed in resultsNames(dds)
                            # When using this argument, per-group mean expr. levels won't be computed
    sig_only = FALSE,       # In output df, only include significantly DE genes
    p_tres = 0.05,          # Adj. p-value threshold for DE significance
    lfc_tres = 0,           # Log2-fold change threshold for DE significance
    mean_tres = 0,          # Mean expression level threshold for DE significance
    check_median_diff = FALSE, # Check whether median expression levels differ (will change isDE column)
    count_df = NULL,        # Optional: df with normalized counts to add to the results table
    annot = NULL            # Optional: df with gene annotations to add to the results table
  ) {

  # Get final contrast
  if (is.null(contrasts)) {
    stopifnot(!is.null(fct))
    stopifnot(!is.null(comp))
    fcontrast <- c(fct, comp)
  } else {
    fcontrast <- list(contrasts)
  }
  
  # Get DEseq results
  res <- results(
    dds,
    contrast = fcontrast,
    lfcThreshold = lfc_tres,
    alpha = p_tres,
    tidy = TRUE
    ) |>
    dplyr::rename(
      gene = row,
      lfc = log2FoldChange,
      mean = baseMean,
      p = pvalue
    ) |>
    dplyr::select(-lfcSE, -stat) |>
    arrange(padj) |>
    as_tibble()
  
  if (is.null(contrasts)) {
    res <- res |>
      mutate(
        group1 = comp[1],
        group2 = comp[2],
        contrast = paste0(comp, collapse = "_")
        )
  }

  # Include mean of normalized counts
  if (!is.null(count_df) & is.null(contrasts)) {
    fcount_df <- count_df |> dplyr::filter(.data[[fct]] %in% comp)
    fcount_df[[fct]] <- factor(fcount_df[[fct]], levels = c(comp[1], comp[2]))
    
    group_means <- fcount_df |>
      group_by(gene, .data[[fct]]) |>
      summarize(mean = mean(count), .groups = "drop") |>
      pivot_wider(id_cols = gene, values_from = mean, names_from = all_of(fct))
    colnames(group_means)[2:3] <- c("mean1", "mean2")
    
    overall_means <- fcount_df |>
      group_by(gene) |>
      summarize(mean = mean(count), .groups = "drop")
    
    fcount_df <- dplyr::left_join(group_means, overall_means, by = "gene")
    res <- dplyr::left_join(dplyr::select(res, -mean), fcount_df, by = "gene")
  }
  
  # Include median of normalized counts
  if (!is.null(count_df) & is.null(contrasts)) {
    fcount_df <- count_df |> dplyr::filter(.data[[fct]] %in% comp)
    
    group_medians <- fcount_df |>
      group_by(gene, .data[[fct]]) |>
      summarize(median = median(count), .groups = "drop") |>
      pivot_wider(id_cols = gene, values_from = median, names_from = all_of(fct))
    colnames(group_medians)[2:3] <- c("median1", "median2")
    
    res <- dplyr::left_join(res, group_medians, by = "gene")
  }
  
  # Determine whether a gene is DE & add 'isDE' column to indicate this
  if (!is.null(count_df)) {
    res <- res |> mutate(
      isDE = ifelse(
        padj < p_tres & abs(lfc) > lfc_tres & (mean1 > mean_tres | mean2 > mean_tres),
        TRUE,
        FALSE
        ))
  } else {
    res <- res |> mutate(
      isDE = ifelse(
        padj < p_tres & abs(lfc) > lfc_tres & mean > mean_tres,
        TRUE,
        FALSE
        ))
  }

  # Only mark genes with a difference in the median count as significant
  if (check_median_diff == TRUE)
  res <- res |>
    mutate(
      median_diff = case_when(
        lfc > 0 & round(median1, 1) > round(median2, 1) ~ TRUE,
        lfc < 0 & round(median1, 1) < round(median2, 1) ~ TRUE,
        .default = FALSE
      ),
      isDE = ifelse(median_diff == FALSE, FALSE, isDE) 
    )
  
  # Only keep significant genes
  if (sig_only == TRUE) res <- res |> dplyr::filter(isDE == TRUE)

  # Add gene annotation
  if (!is.null(annot)) res <- dplyr::left_join(res, annot, by = "gene")

  # Arrange by adj p-value
  res <- res |> arrange(padj, -abs(lfc))
  
  # Report
  n_sig <- sum(res$isDE, na.rm = TRUE)
  n_up <- nrow(dplyr::filter(res, lfc > 0 & isDE == TRUE))
  n_down <- nrow(dplyr::filter(res, lfc < 0 & isDE == TRUE))
  if (is.null(contrasts)) comp_str <- paste0(comp[1], " vs ", comp[2])
  if (!is.null(contrasts)) comp_str <- paste0(contrasts, collapse = " - ")
  message(comp_str, " - Nr DEG: ", n_sig, " (", n_up, "/", n_down, " up/down in group1)")
  
  # Return the final results df
  return(res)
}

# Run the extract_DE function for all pairwise comparisons of a factor
extract_DE_all <- function(dds, fct, count_df = NULL, annot = NULL) {
  lvls <- levels(colData(dds)[[fct]])
  combs <- as.list(as.data.frame(combn(lvls, 2)))
  
  extract_DE2 <- function(lvl1, lvl2) {
    extract_DE(dds = dds, fct = fct, comp = c(lvl1, lvl2),
               count_df = count_df, annot = annot)
  } 
  
  map_dfr(.x = combs, .f = ~extract_DE2(lvl1 = .x[1], lvl2 = .x[2]))
}

# Function to provide shrunken LFC estimates
shrink_lfc <- function(
    dds,                # DESeq object
    fct,                # focal factor (column name)
    comp,               # vector of two with focal factor levels (column values)
    lfc_tres = 1,       # If set to 0, original p-values will be used; otherwise, LFC-based s-values
    p_tres = 0.05,      # P-value threshold
    s_tres = 0.005      # S-value threshold
  ) {

  coef <- paste0(fct, "_", paste0(comp, collapse = "_vs_"))
  message("\nCoefficient: ", coef)

  if (!coef %in% resultsNames(dds)) {
    message("This contrast is not in resultsNames, so we need to rerun DESeq()")
    dds[[fct]] <- relevel(dds[[fct]], ref = comp[2])
    design(dds) <- as.formula(paste("~", fct))
    dds <- DESeq(dds)
  }

  res <- lfcShrink(dds,
                   coef = coef,
                   type = "apeglm",
                   lfcThreshold = lfc_tres)

  res <- res |>
    as.data.frame() |>
    as_tibble() |>
    rownames_to_column("gene") |>
    dplyr::rename(mean = baseMean,
                  lfc = log2FoldChange) |>
    dplyr::select(-lfcSE) |>
    mutate(group1 = comp[1],
           group2 = comp[2],
           contrast = paste0(comp, collapse = "_"))

  if (lfc_tres == 0) {
    res <- res |> mutate(isDE = ifelse(padj < p_tres, TRUE, FALSE))
  } else {
    res <- res |> mutate(isDE = ifelse(svalue < tres, TRUE, FALSE))
  }

  # Report
  if (lfc_tres == 0) {
    n_sig <- sum(res$padj < p_tres, na.rm = TRUE)
    message(comp[1], " vs ", comp[2], " - Nr DEGs (from padj):    ", n_sig)
  } else {
    n_sig <- sum(res$svalue < s_tres, na.rm = TRUE)
    message(comp[1], " vs ", comp[2], " - Nr DEGs (from s-value):   ", n_sig)
  }

  return(res)
}


# Function to normalize counts from a DESeq2 object
norm_counts <- function(
    dds,                     # DESeq2 object
    transform = "rlog",      # Normalization/transformation method: either 'vst', 'rlog', or 'lib_size'
    annot = NULL,            # Gene ID column should be named 'gene'
    return_matrix = FALSE,   # Don't transform to tidy format & don't add metadata
    blind = TRUE,            # Whether to take statistical design of dds into account
    design = NULL            # Use this statistical design (will force 'blind' to FALSE)
    ) {
  
  # Set the design
  if (!is.null(design)) {
    design(dds) <- formula(design)
    blind <- FALSE
  }

  # Normalize the counts
  if (transform == "vst") {
    message("Performing a vst transformation...")
    count_mat <- assay(vst(dds, blind = blind))
  } else if (transform == "rlog") {
    message("Performing an rlog transformation...")
    # Suppress messages to avoid "vst is much faster transformation - message"
    count_mat <- suppressMessages(assay(rlog(dds, blind = blind)))
  } else if (transform == "lib_size") {
    message("Only correcting for library size...")
    dds <- estimateSizeFactors(dds)
    count_mat <- sweep(assay(dds), 2, sizeFactors(dds), "/")
  } else if (transform == "none") {
    count_mat <- counts(dds)
  } else {
    stop("Unknown transformation method '", transform, "'")
  }

  # Stop here if there's no metadata
  if (return_matrix == TRUE) return(count_mat)

  # Get metadata from dds if not provided
  meta_df <- as.data.frame(colData(dds))
  meta_df$sample <- rownames(meta_df)
  rownames(meta_df) <- NULL

  # Get a long-format count df with metadata
  count_df <- as.data.frame(count_mat) |>
    rownames_to_column("gene") |>
    pivot_longer(-gene, names_to = "sample", values_to = "count") |>
    dplyr::left_join(meta_df, by = "sample")

  if (!is.null(annot)) count_df <- count_df |> dplyr::left_join(annot, by = "gene")
  
  return(count_df)
}
