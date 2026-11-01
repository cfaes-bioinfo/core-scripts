if (!"ggiraph" %in% installed.packages()) install.packages("ggiraph")
if (!"ggrepel" %in% installed.packages()) install.packages("ggrepel")
if (!"pheatmap" %in% installed.packages()) install.packages("pheatmap")
if (!"ggforce" %in% installed.packages()) install.packages("ggforce")
if (!"patchwork" %in% installed.packages()) install.packages("patchwork")
if (!"RColorBrewer" %in% installed.packages()) install.packages("RColorBrewer")
if (!"ggvenn" %in% installed.packages()) install.packages("ggvenn")
if (!"scico" %in% installed.packages()) install.packages("scico")
if (!"PCAtools" %in% installed.packages()) BiocManager::install("PCAtools")

# Function to make an MA plot
pMA <- function(
  deseq_results, # should be DE results df from extract_DE()
  rm_padj_na = TRUE,
  ptsize_nonsig = 1,
  ptsize_sig = 1,
  ptcol_sig = "blue",
  alpha_nonsig = 0.3,
  alpha_sig = 0.3,
  x_min = NA,
  contrast = NULL,
  x_breaks = c(1, 10, 100, 1000, 10000, 100000) # Use 'waiver()' to get auto-breaks
) {
  # Subset to results for a specific contrast
  if (!is.null(contrast)) {
    fcontrast <- contrast
    deseq_results <- deseq_results |> dplyr::filter(contrast %in% fcontrast)
  }

  # Remove genes with NA as the adj. p-value
  if (rm_padj_na == TRUE) {
    message("Removing genes with NA as the adj. pvalue...")
    deseq_results <- deseq_results |> dplyr::filter(!is.na(padj))
  }

  # Make all NA isDE value FALSE, so they will be plotted
  deseq_results <- deseq_results |>
    mutate(isDE = ifelse(is.na(isDE), FALSE, isDE))

  # Labels
  xlab <- "Mean of normalized counts"
  ylab <- expression("Log"[2] * "-fold change")

  # Create the plot
  p <- ggplot() +
    geom_point(
      data = dplyr::filter(deseq_results, isDE == FALSE),
      aes(x = mean, y = lfc),
      shape = 21,
      fill = "grey80",
      color = "grey40",
      size = ptsize_nonsig,
      alpha = alpha_nonsig
    ) +
    geom_point(
      data = dplyr::filter(deseq_results, isDE == TRUE),
      aes(x = mean, y = lfc),
      shape = 21,
      fill = ptcol_sig,
      color = ptcol_sig,
      size = ptsize_sig,
      alpha = alpha_sig
    ) +
    scale_x_log10(
      labels = scales::comma_format(accuracy = 1),
      breaks = x_breaks
    ) +
    coord_cartesian(xlim = c(x_min, NA)) +
    geom_hline(yintercept = 0) +
    guides(color = "none") +
    labs(x = xlab, y = ylab) +
    theme(
      panel.grid.minor = element_blank(),
      plot.title = element_text(size = 14, hjust = 0.5)
    )

  if (!is.null(contrast)) {
    if (length(fcontrast) > 1) p <- p + facet_wrap(vars(contrast))
  }

  return(p)
}

# Interactive volcano plot
pvolci <- function(
  DE_df, # Output from extract_DE()
  # - NOTE: Will use columns 'gene', 'gene_name', 'gene_description'
  # - NOTE: Need to call 'girafe(ggobj = p)' on output!
  shape_by = NULL, # Column in DE_df for different shapes
  fill_by = "contrast", # Column in DE_df for different fill colors
  sig_only = TRUE, # Whether to plot all (FALSE) or only significant (TRUE) genes
  add_ids = FALSE, # Whether to add gene IDs with ggrepel
  id_column = "gene_name", # Gene ID column to use when add_ids == TRUE
  colors = NULL, # Optionally provide a vector with fill colors for fill_by variable
  point_size = 2 # Size of the points (each point is a gene)
) {
  # Remove genes with NA as the adj. pvalue
  DE_df <- DE_df |> dplyr::filter(!is.na(padj))

  # Remove non-significant genes
  if (sig_only == TRUE) {
    DE_df <- DE_df |> dplyr::filter(isDE == TRUE)
  }

  # Get log10 of padj to remove Infinite values
  DE_df <- DE_df |>
    mutate(padj = -log10(padj)) |>
    dplyr::filter(!is.infinite(padj))

  # Arrange
  DE_df <- DE_df |>
    group_by(contrast) |>
    dplyr::arrange(-padj, -abs(lfc), .by_group = TRUE) |>
    ungroup()

  # Make sure the gene info columns exist
  if (!"gene" %in% colnames(DE_df)) {
    warning("Column gene does not exist")
    DE_df$gene <- NA
  }
  if (!"gene_name" %in% colnames(DE_df)) {
    warning("Column gene_name does not exist")
    DE_df$gene_name <- NA
  }
  if (!"gene_description" %in% colnames(DE_df)) {
    warning("Column gene_description does not exist")
    DE_df$gene_description <- NA
  }

  # Set default point shape
  update_geom_defaults("point", list(shape = 21))

  # Make the base plot with non-significant genes
  p <- ggplot(DE_df) +
    aes(x = lfc, y = padj) +
    geom_point(
      data = dplyr::filter(DE_df, isDE == FALSE),
      fill = "grey80",
      color = "grey40",
      size = point_size,
      shape = 21,
      alpha = 0.3
    )

  # Add points for significant genes
  p <- p +
    ggiraph::geom_point_interactive(
      data = dplyr::filter(DE_df, isDE == TRUE),
      mapping = aes(
        fill = if (!is.null(fill_by)) .data[[fill_by]],
        tooltip = paste(gene, "\n", gene_name, "\n", gene_description)
      ),
      size = point_size,
      shape = 21,
      color = "grey20",
      alpha = 0.5
    )

  # Plot polishing
  xlab <- expression("Log"[2] * "-fold change")
  ylab <- expression("-Log"[10] * " of adj. P")

  p <- p +
    geom_vline(xintercept = 0, color = "grey30") +
    scale_x_continuous(expand = expansion(mult = c(0.02, 0.02))) +
    scale_y_continuous(expand = expansion(mult = c(0, 0.02))) +
    labs(x = xlab, y = ylab) +
    theme_bw() +
    theme(
      panel.grid.minor = element_blank(),
      legend.position = "top"
    )

  # Don't include fill color legend if coloring by contrast
  if (fill_by == "contrast") {
    p <- p + guides(fill = "none")
  } else {
    p <- p + guides(fill = guide_legend(override.aes = list(shape = 21)))
  }

  # Add fill color scheme
  if (is.null(colors)) {
    p <- p + scale_fill_brewer(palette = "Dark2", name = fill_by)
  } else {
    p <- p + scale_fill_manual(values = colors, name = fill_by)
  }

  # Add shape scheme
  if (!is.null(shape_by)) {
    n_shapes <- length(unique(DE_df[[shape_by]]))
    shapes <- c(21:25)[1:n_shapes]
    p <- p + scale_shape_manual(values = shapes, name = shape_by)
  }

  # Add gene IDs
  if (add_ids == TRUE) {
    DE_df[[id_column]] <- str_trunc(DE_df[[id_column]], width = 35)

    p <- p +
      ggrepel::geom_text_repel(
        data = slice_head(DE_df, n = 10, by = contrast),
        mapping = aes(label = .data[[id_column]]),
        max.overlaps = 20,
        min.segment.length = 0.1,
        color = "grey50",
        fontface = "italic"
      )
  }

  print(p)
  return(p)
}

# Volcano plot
pvolc <- function(
  DE_df, # Output from extract_DE(); requires 'isDE' and 'contrast' columns
  # If multiple contrasts are present, the function will facet based on contrast
  shape_by = NULL, # Column in DE_df for different shapes
  fill_by = "contrast", # Column in DE_df for different fill colors
  sig_only = TRUE, # Whether to plot all (FALSE) or only significant (TRUE) genes
  add_ids = FALSE, # Whether to add gene IDs of top-10 DEGs with ggrepel
  id_column = "gene_name", # Gene ID column to use when add_ids == TRUE
  colors = NULL, # Optionally provide a vector with fill colors for fill_by variable
  point_size = 2, # Size of the points (each point is a gene)
  plot_grid = FALSE, # Facet in a grid format with facet_grid() (instead of facet_wrap())
  grid_rows = NULL, # For gridwise faceting, which variable to facet across rows
  grid_cols = NULL, # For gridwise faceting, which variable to facet across columns
  facet_scales = "fixed"
) {
  # Remove genes with NA as the adj. pvalue
  DE_df <- DE_df |> dplyr::filter(!is.na(padj))

  # Remove non-significant genes
  if (sig_only == TRUE) {
    DE_df <- DE_df |> dplyr::filter(isDE == TRUE)
  }

  # Get log10 of padj to remove Infinite values
  DE_df <- DE_df |>
    mutate(padj = -log10(padj)) |>
    dplyr::filter(!is.infinite(padj))

  # Sort by p-value and LFC within contrasts
  DE_df <- DE_df |>
    group_by(contrast) |>
    dplyr::arrange(-padj, -abs(lfc), .by_group = TRUE) |>
    ungroup()

  # Set default point shape
  update_geom_defaults("point", list(shape = 21))

  # Make the base plot with non-significant genes
  p <- ggplot(DE_df) +
    aes(x = lfc, y = padj) +
    geom_point(
      data = dplyr::filter(DE_df, isDE == FALSE),
      fill = "grey80",
      color = "grey40",
      size = point_size,
      shape = 21,
      alpha = 0.3
    )

  # Add points for significant genes
  p <- p +
    geom_point(
      data = dplyr::filter(DE_df, isDE == TRUE),
      mapping = aes(
        fill = if (!is.null(fill_by)) .data[[fill_by]],
        shape = if (!is.null(shape_by)) .data[[shape_by]]
      ),
      size = point_size,
      color = "grey20",
      alpha = 0.5
    )

  # Plot polishing
  xlab <- expression("Log"[2] * "-fold change")
  ylab <- expression("-Log"[10] * " of adj. P")

  p <- p +
    geom_vline(xintercept = 0, color = "grey30") +
    scale_x_continuous(expand = expansion(mult = c(0.02, 0.02))) +
    scale_y_continuous(expand = expansion(mult = c(0, 0.02))) +
    labs(x = xlab, y = ylab) +
    theme_bw() +
    theme(
      panel.grid.minor = element_blank(),
      legend.position = "top"
    )

  # Don't include fill color legend if coloring by contrast
  if (fill_by == "contrast") {
    p <- p + guides(fill = "none")
  } else {
    p <- p + guides(fill = guide_legend(override.aes = list(shape = 21)))
  }

  # Add fill color scheme
  if (is.null(colors)) {
    p <- p + scale_fill_brewer(palette = "Dark2", name = fill_by)
  } else {
    p <- p + scale_fill_manual(values = colors, name = fill_by)
  }

  # Add shape scheme
  if (!is.null(shape_by)) {
    n_shapes <- length(unique(DE_df[[shape_by]]))
    shapes <- c(21:25)[1:n_shapes]
    p <- p + scale_shape_manual(values = shapes, name = shape_by)
  }

  # Add gene IDs
  if (add_ids == TRUE) {
    DE_df[[id_column]] <- str_trunc(DE_df[[id_column]], width = 35)
    p <- p +
      ggrepel::geom_text_repel(
        data = slice_head(DE_df, n = 10, by = contrast),
        mapping = aes(label = .data[[id_column]]),
        max.overlaps = 20,
        min.segment.length = 0.1,
        color = "grey50",
        fontface = "italic"
      )
  }

  # Faceting
  if (length(unique(DE_df$contrast)) > 1 && plot_grid == FALSE) {
    p <- p + facet_wrap(vars(contrast), nrow = 1, scales = facet_scales)
  }
  if (plot_grid == TRUE) {
    p <- p +
      facet_grid(
        rows = vars(!!sym(grid_rows)),
        cols = vars(!!sym(grid_cols)),
        scales = facet_scales
      )
  }

  print(p)
  return(p)
}

# Heatmap with ComplexHeatmap
cheatmap <- function(
  genes,
  count_mat,
  meta_df,
  groups = NULL,
  show_rownames = TRUE,
  show_colnames = FALSE,
  cluster_rows = TRUE,
  scale = FALSE,
  logtrans = FALSE,
  heat_color_scheme = "blue_black_yellow",
  heat_colors = NULL,
  ...
) {
  suppressPackageStartupMessages(library(ComplexHeatmap))

  # Set up 'groups' (factors) by which to group samples
  if (!is.null(groups)) {
    # Arrange metadata according to the columns with included factors
    meta_df <- meta_df |>
      dplyr::select(all_of(groups)) |>
      arrange(across(all_of(groups)))

    # Set colors
    col_list <- list()
    palettes <- c("Dark2", "Set1", "Set2", "Set3")
    for (i in seq_along(groups)) {
      group <- groups[i]
      palette <- palettes[i]

      if (is.factor(meta[[group]])) {
        levs <- levels(meta[[group]])
      }
      if (!is.factor(meta[[group]])) {
        levs <- unique(meta[[group]])
      }

      colors <- suppressWarnings(
        RColorBrewer::brewer.pal(n = length(levs), name = palette)[
          1:length(levs)
        ]
      )
      col_list[[group]] <- colors
      names(col_list[[group]]) <- levs
    }

    # Set final annotation
    annot <- HeatmapAnnotation(
      df = meta_df,
      col = col_list
    )
  } else {
    # Don't include metadata if no groups are provided
    meta_df <- NA
  }

  # Select and arrange count matrix
  fmat <- count_mat[
    match(genes, rownames(count_mat)),
    match(rownames(meta_df), colnames(count_mat))
  ]
  fmat <- as.matrix(fmat)

  # Scale matrix
  if (scale == TRUE) {
    fmat <- t(scale(t(fmat)))
  } else if (logtrans == TRUE) {
    fmat <- log10(fmat)
    fmat[fmat == -Inf] <- 0
  }

  # Define expression-level colors
  if (is.null(heat_colors)) {
    if (heat_color_scheme == "blue_yellow_red") {
      heat_colors <- colorRampPalette(rev(RColorBrewer::brewer.pal(
        n = 7,
        name = "RdYlBu"
      )))(100)
    } else if (heat_color_scheme == "blue_black_yellow") {
      heat_colors <- colorRampPalette(c('dodgerblue', 'black', 'yellow'))(100)
    } else {
      stop(
        "'heat_color_scheme' should be 'blue_yellow_red' or 'blue_black_yellow', or 'heat_colors' should be defined"
      )
    }
  }

  if (scale == TRUE) {
    # Set min. and max. expression counts for colors (avoid effects of outliers)
    min_count <- -3
    max_count <- 3
  } else {
    min_count <- quantile(fmat, probs = 0.01)
    max_count <- quantile(fmat, probs = 0.99)
  }
  my_breaks <- seq(min_count, max_count, length.out = 100)
  color_fun <- circlize::colorRamp2(my_breaks, heat_colors)

  # Truncate long names
  row.names(fmat) <- str_trunc(row.names(fmat), width = 20, ellipsis = "")

  # Legend name
  if (scale == TRUE) {
    heat_legend_name <- "Normalized\n& scaled\ngene count"
  } else if (logtrans == TRUE) {
    heat_legend_name <- "Normalized &\nlog-transformed\ngene count"
  } else {
    heat_legend_name <- "Normalized\ngene count"
  }

  # Create the heatmap
  hm <- Heatmap(
    matrix = fmat,
    top_annotation = annot,
    col = color_fun,
    name = heat_legend_name,
    cluster_columns = FALSE,
    show_column_names = FALSE,
    row_names_gp = gpar(fontsize = 10)
  )

  draw(hm, merge_legend = TRUE)
}

# Heatmap plot showing abundances for multiple/many genes
pheat <- function(
  genes, # Vector with IDs of genes to include
  count_mat, # Count matrix (with gene names as rownames)
  meta_df = NULL, # Metadata (with sample IDs as rownames) (required if e.g. using 'groups' or 'mean_by')
  annot_df = NULL, # Dataframe with gene annotation
  samples = NULL, # Vector with IDs of samples to include
  groups = NULL, # Variable(s) (i.e., column name(s)) from 'meta_df' to show as groups in color bar(s) at top of heatmap
  mean_by = NULL, # Variable (i.e., column name) from 'meta_df' to compute means by
  #   This will show the mean_by group names at the bottom;
  #   to also get a color bar up top, specify the same variable
  show_rownames = TRUE, # Whether to show row (gene) names
  show_colnames = FALSE, # Whether to show column (sample) names
  cluster_rows = TRUE, # Whether to perform and show hierarchical clustering for the rows (genes)
  cluster_cols = FALSE, # Whether to perform and show hierarchical clustering for the columns (samples)
  scale = "row", # Use row-wise (=gene-wise) Z-score scaling, so absolute expression levels don't matter,
  #   which helps visualize among-sample differences for genes with v different expression levels
  #   Alternatively, use 'none' or 'column'
  fontsize_row = 10, # Font size of gene ID label
  fontsize_col = NULL, # Font size of the sample/group label
  nchar_gene = NULL, # Truncate the gene name/ID at this nr of characters (default: 20 w/o annot, 40 w/ annot)
  gene_id = FALSE, # When annotation df is provided, retain gene ID in addition to name/descrip
  colors = NULL, # Vector with colors for the color scale
  ... # Other arguments to be passed to the pheatmap::pheatmap function
) {
  # Rename count matrix
  fmat <- count_mat

  # Select samples
  if (!is.null(samples)) {
    fmat <- fmat[, match(samples, colnames(fmat))]
    if (!is.null(meta_df)) meta_df <- meta_df[row.names(meta_df) %in% samples, ]
  }

  # Compute per-group means
  if (!is.null(mean_by)) {
    if ("sample" %in% colnames(meta_df)) {
      meta_df$sample <- NULL
    }
    fmat <- as.data.frame(fmat) |>
      rownames_to_column("gene") |>
      pivot_longer(cols = -gene, names_to = "sample", values_to = "count") |>
      left_join(meta_df |> rownames_to_column("sample"), by = "sample") |>
      summarize(count = mean(count), .by = all_of(c("gene", mean_by))) |>
      pivot_wider(names_from = all_of(mean_by), values_from = count) |>
      column_to_rownames("gene") |>
      as.matrix()

    # Only when the 'groups' arg is used, show colors for them
    meta_df <- meta_df |> distinct(.data[[mean_by]], .keep_all = TRUE)
    rownames(meta_df) <- meta_df[[mean_by]]

    # Always show column names when using per-group means, etc
    show_colnames <- TRUE
    if (is.null(fontsize_col)) {
      fontsize_col <- 12
    }
    angle_col <- 0
  } else {
    # When not using per-group mean
    if (is.null(fontsize_col)) {
      fontsize_col <- 10
    }
    angle_col <- 270
  }

  # Arrange metadata according to the columns with included factors
  if (!is.null(groups)) {
    meta_df <- meta_df |>
      dplyr::select(all_of(groups)) |>
      arrange(across(all_of(groups)))
  }

  # Select and arrange count matrix
  fmat <- as.matrix(fmat[match(genes, rownames(fmat)), ])
  if (!is.null(meta_df)) {
    fmat <- fmat[, match(rownames(meta_df), colnames(fmat))]
  }

  # Don't include metadata if 'groups' is not used
  if (is.null(groups)) {
    meta_df <- NA
  }
  if (is.null(meta_df)) {
    meta_df <- NA
  }

  # Replace the gene IDs if an annotation dataframe is provided
  if (!is.null(annot_df)) {
    # Get gene names/descriptions - if missing, then use gene ID
    gene_names <- annot_df[[1]][match(rownames(fmat), rownames(annot_df))]
    gene_names[which(is.na(gene_names))] <- rownames(fmat)[which(is.na(
      gene_names
    ))]

    if (gene_id == TRUE) {
      rownames(fmat) <- paste0(rownames(fmat), ": ", gene_names)
    }
    if (gene_id == FALSE) {
      rownames(fmat) <- gene_names
    }
    if (is.null(nchar_gene)) nchar_gene <- 40
  } else {
    if (is.null(nchar_gene)) nchar_gene <- 20
  }

  # If many features are included, reduce the cell (row) height & font size
  cellheight <- ifelse(length(genes) > 20, NA, 20)
  fontsize_row <- ifelse(length(genes) > 40, 6, fontsize_row)

  # Truncate long gene names
  rownames(fmat) <- str_trunc(
    row.names(fmat),
    width = nchar_gene,
    ellipsis = ""
  )

  # Colors
  if (is.null(colors)) {
    #colors <- colorRampPalette(rev(brewer.pal(n = 7, name = "RdYlBu")))(100)
    colors <- scico::scico(100, palette = "bam")
  }

  # Create the plot
  p <- pheatmap::pheatmap(
    mat = fmat,
    color = colors,
    annotation_col = meta_df,
    cluster_rows = cluster_rows,
    cluster_cols = cluster_cols,
    show_rownames = show_rownames,
    show_colnames = show_colnames,
    cellheight = cellheight,
    fontsize = 10,
    fontsize_row = fontsize_row,
    fontsize_col = fontsize_col,
    angle_col = angle_col,
    cex = 1,
    scale = scale,
    ...
  )

  return(p)
}


# Boxplot showing abundances for a single gene
#TODO - Allow for annotation column in count_df, instead of separate annot df
pbox <- function(
  gene, # Gene ID
  count_df, # Count df with column 'count' with counts to plot
  x, # What to plot along the x-axis (column from count_df)
  color_by = NULL, # What to color the boxes and points by (column from count_df)
  facet_by = NULL, # What to facet the plot by (column from count_df)
  facet_scales = "fixed",
  annot = NULL, # Annotation: gene info for plot title
  colors = NULL, # Manually provide colors
  log_scale = FALSE, # Whether counts (y-axis) should be on a y-scale
  ymin = NA, # Force a min. value for the y-axis
  xlab = NULL,
  return_plot = FALSE # Whether to return the plot object
) {
  # Rename gene variable
  fgene <- gene

  # Process annotation
  if (!is.null(annot)) {
    annot <- annot |> janitor::clean_names()
    id_col_name <- colnames(annot)[1]

    if ("gene_description" %in% colnames(annot)) {
      g_descrip <- annot |>
        dplyr::filter(.data[[id_col_name]] == fgene) |>
        pull(gene_description) |>
        str_trunc(width = 50)
    } else {
      g_descrip <- NA
    }

    if ("gene_name" %in% colnames(annot)) {
      g_name <- annot |>
        dplyr::filter(.data[[id_col_name]] == fgene) |>
        pull(gene_name)
    } else {
      g_name <- NA
    }

    if (!is.na(g_name)) {
      ptitle <- g_name
      if (!is.na(g_descrip)) {
        psub <- paste0(g_descrip, "\n", fgene)
      }
      if (is.na(g_descrip)) psub <- fgene
    } else {
      ptitle <- fgene
      if (!is.na(g_descrip)) {
        psub <- paste0(g_descrip)
      }
      if (is.na(g_descrip)) psub <- NULL
    }
  } else {
    ptitle <- fgene
    psub <- NULL
  }

  # Filter to contain only focal ID
  count_df <- count_df |> dplyr::filter(gene %in% fgene)

  # Base plot
  p <- ggplot(count_df) +
    aes(y = count, x = .data[[x]])
  if (!is.null(color_by)) {
    p <- p + aes(color = .data[[color_by]])
  }

  # Add boxplot
  p <- p + geom_boxplot(outlier.shape = NA)

  # Add points
  if (!is.null(color_by)) {
    # With color-aesthetic, use jitter-dodge and smaller points:
    p <- p +
      geom_point(
        position = position_jitterdodge(jitter.width = 0.2, jitter.height = 0),
        size = 2.5
      )
  } else {
    # Withour color aesthetic
    p <- p +
      geom_point(
        position = position_jitter(width = 0.2, height = 0),
        size = 2.5,
        color = "grey40"
      )
  }

  # Facet
  if (!is.null(facet_by)) {
    p <- p +
      facet_wrap(
        vars(!!sym(facet_by)),
        nrow = 1,
        scales = facet_scales,
        labeller = "label_both"
      )
  }

  # Plot formatting
  p <- p +
    labs(
      title = ptitle,
      subtitle = psub,
      x = xlab
    ) +
    theme(
      legend.position = "right",
      plot.title = element_text(hjust = 0.5, face = "bold.italic"),
      plot.subtitle = element_text(hjust = 0.5, face = "plain"),
      panel.grid.major.x = element_blank(),
      panel.grid.minor.y = element_blank(),
      plot.margin = unit(c(0.5, 0.5, 1, 0.5), "cm")
    )

  # No legend needed if color-aes is same as x-aes
  if (!is.null(color_by)) {
    if (x == color_by | facet_by == color_by) p <- p + guides(color = "none")
  }

  # Y scale and label
  if (log_scale == TRUE) {
    p <- p +
      scale_y_log10(labels = scales::comma) +
      labs(y = "Gene count (log10-scale)")
  } else {
    p <- p +
      scale_y_continuous(
        labels = scales::comma,
        limits = c(ymin, NA),
        expand = expansion(mult = c(0.03, 0.03))
      ) +
      labs(y = "Gene count")
  }

  # Color scheme
  if (is.null(colors)) {
    p <- p + scale_color_brewer(palette = "Set1")
  }
  if (!is.null(colors)) {
    p <- p + scale_color_manual(values = colors)
  }

  print(p)
  if (return_plot == TRUE) return(p)
}


# Wrapper function to combine 4 single-gene boxplots
p4box <- function(
  genes,
  count_df,
  annot = NULL,
  x,
  color_by,
  colors = NULL,
  ...
) {
  suppressPackageStartupMessages(library(patchwork))

  p1 <- pbox(genes[1], count_df, annot, cols, theme_base_size = 11, ...) +
    theme(
      axis.title.x = element_blank(),
      axis.text.x = element_blank(),
      plot.margin = margin(5.5, 1, 5.5, 5.5, "pt")
    )

  p2 <- pbox(genes[2], count_df, annot, cols, theme_base_size = 11, ...) +
    theme(
      axis.title = element_blank(),
      axis.text.x = element_blank(),
      plot.margin = margin(5.5, 1, 5.5, 5.5, "pt")
    )

  p3 <- pbox(genes[3], count_df, annot, cols, theme_base_size = 11, ...) +
    theme(plot.margin = margin(5.5, 1, 5.5, 5.5, "pt"))

  p4 <- pbox(genes[4], count_df, annot, cols, theme_base_size = 11, ...) +
    theme(
      axis.title.y = element_blank(),
      plot.margin = margin(5.5, 1, 5.5, 5.5, "pt")
    )

  p <- (p1 + p2) / (p3 + p4)
  print(p)
}

# Function to create a PCA the same way as the DESeq2 function
# (The DEseq function uses `prcomp()` under the hood)
pca_prcomp <- function(
  dds, # DESeq2 object
  transform = "rlog", # Normalization procedure, either 'rlog' or 'vst'
  ntop = 500 # Top n most variable genes to include
) {
  message("Using the top ", ntop, " most highly variable genes...")

  # Normalize the data
  if (transform == "vst") {
    dds_norm <- vst(dds, blind = TRUE)
  }
  if (transform == "rlog") {
    dds_norm <- rlog(dds, blind = TRUE)
  }

  # Run the PCA
  rv <- rowVars(assay(dds_norm))
  select <- order(rv, decreasing = TRUE)[seq_len(min(ntop, length(rv)))]
  pca <- prcomp(t(assay(dds_norm)[select, ]))

  # Prep data for plotting
  percent_var <- round(pca$sdev^2 / sum(pca$sdev^2) * 100, 2)
  pca_df <- as.data.frame(cbind(colData(dds_norm), pca$x))

  # Put everything in a list
  pca_res <- list(df = pca_df, percent_var = percent_var)

  return(pca_res)
}

# Function to run the PCA using the PCAtools `pca()` function
pca_pcatools <- function(
  dds = NULL, # Input option 1: a DESeq object
  count_mat = NULL, # Input option 2: A (normalized) count matrix
  remove_prop = 0.1, # Remove this proportion of variables (genes) with the lowest variance
  transform = "rlog", # Type of normalization
  meta = NULL # If the input is count_mat, use this arg to add metadata
) {
  # If input is a DESeq object, normalize and get metadata
  if (!is.null(dds)) {
    if (transform == "vst") {
      count_mat <- assay(vst(dds, blind = TRUE))
    }
    if (transform == "rlog") {
      count_mat <- assay(rlog(dds, blind = TRUE))
    }
    meta <- colData(dds)
  }

  # Run the PCA
  PCAtools::pca(count_mat, metadata = meta, removeVar = remove_prop)
}

# Function to create a regular PCA plot from PCAtools PCA results
pca_plot <- function(
  pca_res, # PCA results after running `PCA_run()`
  x = "PC1", # Principal component to plot on the x-axis
  y = "PC2", # Principal component to plot on the y-axis
  color_by = NULL, # Vary point color by this variable from the metadata
  fill_by = NULL, # Vary point fill by this variable from the metadata
  shape_by = NULL, # Vary point shape by this variable from the metadata
  ellipse_by = NULL, # Draw ellipses around groups of points by this variable
  add_ids = FALSE, # Add sample names to points TRUE/FALSE
  title = NULL, # Add a title as a string; "NULL" is no title
  aspect_ratio = FALSE, # When TRUE, aspect ratio will be according to % variation for each PC
  pt_size = 5, # Point size
  pt_shape = NULL, # Point shape (defaults: 16 or 21, the latter when using 'fill=')
  interactive = FALSE, # Use ggiraph to make the plot interactive
  # NOTE: need to call 'girafe(ggobj = p)' on output!
  pc_var = TRUE # Indicate % of variation in axis titles
) {
  # Prep the dataframe
  if (class(pca_res) == "pca") {
    # Extract the data from the PCAtools object
    meta <- as.data.frame(pca_res$metadata)
    meta$sample <- rownames(meta)
    df <- as.data.frame(pca_res$rotated)
    df$sample <- rownames(df)
    df <- dplyr::left_join(df, meta, by = "sample")

    # Percent variation explained by each PC
    percent_var <- round(pca_res$variance, 2)
  } else {
    # Expecting a list from the pca_prcomp() function
    df <- pca_res$df
    df$sample <- rownames(df)

    # Percent variation explained by each PC
    percent_var <- pca_res$percent_var
  }

  # Sample names
  if (add_ids == TRUE) {
    names <- pca_res$yvars
  }
  if (add_ids == FALSE) {
    names <- 0
  }

  # Percent variation explained by each PC, and aspect ratio
  x_pct <- percent_var[as.integer(sub("PC", "", x))]
  y_pct <- percent_var[as.integer(sub("PC", "", y))]
  if (aspect_ratio == TRUE) {
    asp <- y_pct / x_pct
  } else {
    asp <- 1
  }

  # Axis labels
  if (pc_var == TRUE) {
    x_lab <- paste0(x, " (", x_pct, "% of variance)")
    y_lab <- paste0(y, " (", y_pct, "% of variance)")
  } else {
    x_lab <- x
    y_lab <- y
  }

  # Create the base plot
  p <- ggplot(data = df) +
    aes(x = .data[[x]], y = .data[[y]])

  # Color aesthethic
  if (!is.null(color_by)) {
    p <- p +
      aes(color = .data[[color_by]]) +
      scale_color_brewer(palette = "Dark2")
  }

  # Fill aesthetic
  if (!is.null(fill_by)) {
    p <- p +
      aes(fill = .data[[fill_by]]) +
      scale_fill_brewer(palette = "Dark2")
    if (is.null(shape_by)) pt_shape <- 21
  } else {
    if (is.null(shape_by)) pt_shape <- 16
  }

  # Shape aesthetic
  if (!is.null(shape_by)) {
    n_shapes <- length(unique(df[[shape_by]]))

    if (!is.null(fill_by)) {
      if (n_shapes > 5) {
        warning(
          "Too many unique values in ",
          shape_by,
          " (can only plot 5 hollow shapes)"
        )
      }
      shapes <- c(21:25)[1:n_shapes]
    } else {
      shapes <- c(15:25)[1:n_shapes]
    }

    p <- p +
      aes(shape = .data[[shape_by]]) +
      scale_shape_manual(values = shapes) +
      guides(fill = guide_legend(override.aes = list(shape = 21)))
  }

  # Add points
  if (interactive == FALSE) {
    # Non-interactive
    if (is.null(shape_by)) {
      p <- p + geom_point(size = pt_size, shape = pt_shape)
    } else {
      if (!is.null(shape_by)) p <- p + geom_point(size = pt_size)
    }
  } else {
    # Interactive
    if (is.null(shape_by)) {
      p <- p +
        ggiraph::geom_point_interactive(
          aes(tooltip = sample),
          size = pt_size,
          shape = pt_shape
        )
    } else {
      p <- p +
        ggiraph::geom_point_interactive(
          aes(tooltip = sample),
          size = pt_size
        )
    }
  }

  # Add sample IDs
  if (add_ids == TRUE) {
    p <- p +
      ggrepel::geom_text_repel(
        aes(label = sample),
        max.overlaps = 20,
        point.padding = 3
      )
  }

  # Add ellipses around groups
  if (!is.null(ellipse_by)) {
    p <- p +
      ggforce::geom_mark_ellipse(
        aes(group = .data[[ellipse_by]]),
        expand = unit(2, "mm"),
        color = "grey60",
        fill = "grey90",
        linetype = "dashed"
      )
  }

  # Plot polishing
  p <- p +
    labs(x = x_lab, y = y_lab, title = title) +
    theme(
      panel.grid.minor = element_blank(),
      axis.text.x = element_text(size = 10),
      axis.text.y = element_text(size = 10),
      plot.title = element_text(hjust = 0.5, color = "grey20"),
      aspect.ratio = asp
    )

  return(p)
}


# Function to create a PCA biplot
pca_biplot <- function(
  pca_res, # PCA results after running `PCA_run()`
  col, # Vary point color by this variable from the metadata
  shape, # Vary point shape by this variable from the metadata
  x = "PC1", # Principal component to plot on the x-axis
  y = "PC2", # Principal component to plot on the y-axis
  n_genes = 5, # Number of genes to plot loadings for
  add_ids = TRUE, # Add sample names to points TRUE/FALSE
  title = NULL # Add a title as a string; "NULL" is no title
) {
  percent_var <- round(pca_res$variance, 2)

  if (add_ids == TRUE) {
    name_idx <- 1:nrow(pca_res$metadata)
  }
  if (add_ids == FALSE) {
    name_idx <- 0
  }

  x_nr <- as.integer(sub("PC", "", x))
  y_nr <- as.integer(sub("PC", "", y))

  p <- biplot(
    pca_res, # `biplot()` function from PCAtools
    x = x,
    y = y,
    selectLab = name_idx,
    showLoadings = TRUE,
    ntopLoadings = n_genes / 2,
    colby = col,
    shape = shape
  ) +
    xlab(paste0(x, " (", percent_var[x_nr], "% of variance)")) +
    ylab(paste0(y, " (", percent_var[y_nr], "% of variance)")) +
    ggtitle(title)

  return(p)
}

# Function to create a Venn diagram
pvenn <- function(
  DE_res, # DE results from extract_DE(): requires 'isDE', 'gene', and 'contrast' columns
  contrasts, # Select the following contrasts from the 'contrast' column
  cat_names = NULL, # Give non-default category (contrast) names
  cat_colors = NULL, # Give non-default (RColorBrewer Set 2) category names
  auto_scale = TRUE # Scale the circles by category size
) {
  # Create the list
  venn_list <- map(
    .x = contrasts,
    .f = function(x) DE_res |> filter(contrast == x, isDE == TRUE) |> pull(gene)
  )

  # Give the list elements names
  if (is.null(cat_names)) {
    cat_names <- contrasts
  }
  names(venn_list) <- cat_names

  # Set the colors
  if (is.null(cat_colors)) {
    cat_colors <- suppressWarnings(
      RColorBrewer::brewer.pal(length(venn_list), name = "Set2")[
        1:length(venn_list)
      ]
    )
  }

  # Make the Venn diagram
  ggvenn::ggvenn(venn_list, fill_color = cat_colors, auto_scale = auto_scale)
}
