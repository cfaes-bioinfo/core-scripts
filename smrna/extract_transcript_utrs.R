#!/usr/bin/env Rscript
#SBATCH --account=PAS0471
#SBATCH --time=30
#SBATCH --mem=8G
#SBATCH --mail-type=FAIL
#SBATCH --job-name=extract_utrs
#SBATCH --output=slurm-%x-%j.out

# DESCRIPTION ------------------------------------------------------------------
# Extract transcript-level 3' UTR sequences from a GTF/GFF and a genome FASTA.
# For transcripts with multiple UTR features (exons), these are joined in
# genomic order and reverse-complemented for minus-strand transcripts.
# Transcripts whose UTR features are on multiple contigs or strands are skipped.
#
# Outputs:
# - Transcript-level UTR FASTA (usable by Miranda)
# - BED12 file with the UTR coordinates (for reproducibility)
# - Optional TargetScan-style UTR table: transcript_id<TAB>species_id<TAB>sequence
#
# Usage example:
#   Rscript extract_transcript_utrs.R --gtf annot.gtf --genome genome.fa \
#       --out_fasta utrs.fa --out_targetscan utrs.tsv
#
# Required R packages: optparse, readr, dplyr, stringr, purrr, Biostrings
# (all are in the Conda env /fs/ess/PAS0471/jelmer/conda/R)
# Version 2026-11-01 by Jelmer Poelstra, https://github.com/cfaes-bioinfo/core-scripts

# SET-UP -----------------------------------------------------------------------
suppressPackageStartupMessages({
  library(optparse)
  library(Biostrings)
  library(tidyverse) # Loaded after Biostrings so that tidyverse functions take precedence
})

# Parse command-line arguments
option_list <- list(
  make_option("--gtf", help = "Annotation file (GTF or GFF3) [required]"),
  make_option("--genome", help = "Genome FASTA file [required]"),
  make_option(
    "--out_fasta",
    help = "Output transcript-level UTR FASTA [required]"
  ),
  make_option(
    "--out_bed12",
    help = "Output BED12 file [default: '<out_fasta>.bed12']"
  ),
  make_option(
    "--out_targetscan",
    help = "Output TargetScan UTR table [default: not created]"
  ),
  make_option(
    "--species_id",
    default = "9999",
    help = "Species ID for the TargetScan table [default: %default]"
  ),
  make_option(
    "--utr_feature",
    default = "three_prime_utr",
    help = "Feature type (column 3) to extract [default: %default]"
  )
)
args <- parse_args(OptionParser(
  usage = "Rscript %prog --gtf <file> --genome <file> --out_fasta <file> [options]",
  option_list = option_list
))

for (opt in c("gtf", "genome", "out_fasta")) {
  if (is.null(args[[opt]])) {
    stop("Option --", opt, " is required", call. = FALSE)
  }
}
gtf_file <- args$gtf
genome_file <- args$genome
fasta_out <- args$out_fasta
bed_out <- args$out_bed12 %||% paste0(fasta_out, ".bed12")
targetscan_out <- args$out_targetscan
for (f in c(gtf_file, genome_file)) {
  if (!file.exists(f)) stop("Input file ", f, " does not exist", call. = FALSE)
}

message("\n# Starting script extract_transcript_utrs.R")
message("Annotation file:  ", gtf_file)
message("Genome FASTA:     ", genome_file)
message("Feature type:     ", args$utr_feature)

# GET UTR COORDINATES ----------------------------------------------------------
gtf_cols <- c(
  "chrom",
  "source",
  "feature",
  "start",
  "end",
  "score",
  "strand",
  "frame",
  "attr"
)
utrs <- read_tsv(
  gtf_file,
  comment = "#",
  col_names = gtf_cols,
  col_types = cols(.default = col_character()),
  progress = FALSE
) |>
  filter(feature == args$utr_feature) |>
  mutate(
    start = as.integer(start),
    end = as.integer(end),
    # Transcript ID: from 'transcript_id' (GTF) or else from 'Parent' (GFF3)
    tx_id = str_match(attr, "(?:^|;)\\s*transcript_id[ =]\\s*\"?([^\";]+)\"?")[,
      2
    ],
    parent = str_match(attr, "(?:^|;)\\s*Parent=\"?([^\";]+)\"?")[, 2] |>
      str_remove("^transcript:"),
    tx_id = coalesce(tx_id, parent)
  ) |>
  filter(!is.na(tx_id), tx_id != "")

if (nrow(utrs) == 0) {
  stop(
    "No '",
    args$utr_feature,
    "' features with transcript IDs found in ",
    gtf_file,
    call. = FALSE
  )
}

# Skip transcripts with UTR parts on multiple contigs or strands
tx_summary <- utrs |>
  summarize(
    n_chrom = n_distinct(chrom),
    n_strand = n_distinct(strand),
    .by = tx_id
  )
n_skipped <- sum(tx_summary$n_chrom > 1 | tx_summary$n_strand > 1)
if (n_skipped > 0) {
  message(
    "WARNING: skipping ",
    n_skipped,
    " transcripts with UTR parts on multiple contigs/strands"
  )
}
utrs <- utrs |>
  semi_join(filter(tx_summary, n_chrom == 1, n_strand == 1), by = "tx_id")

# BED12: one row per transcript, with the UTR parts as blocks (0-based starts)
bed12 <- utrs |>
  mutate(start0 = start - 1L) |>
  arrange(tx_id, start0) |>
  summarize(
    chrom = first(chrom),
    chrom_start = min(start0),
    chrom_end = max(end),
    strand = first(strand),
    n_blocks = n(),
    block_sizes = str_c(end - start0, ",", collapse = ""),
    block_starts = str_c(start0 - min(start0), ",", collapse = ""),
    .by = tx_id
  ) |>
  arrange(tx_id) |>
  transmute(
    chrom,
    chrom_start,
    chrom_end,
    name = tx_id,
    score = 0L,
    strand,
    thick_start = chrom_start,
    thick_end = chrom_end,
    rgb = 0L,
    n_blocks,
    block_sizes,
    block_starts
  )

dir.create(dirname(fasta_out), showWarnings = FALSE, recursive = TRUE)
write_tsv(bed12, bed_out, col_names = FALSE)
message("Number of transcripts with UTRs: ", nrow(bed12))

# EXTRACT SEQUENCES ------------------------------------------------------------
message("\n# Reading the genome FASTA...")
genome <- readDNAStringSet(genome_file)
names(genome) <- str_remove(names(genome), "\\s.*")

missing_chroms <- setdiff(unique(bed12$chrom), names(genome))
if (length(missing_chroms) > 0) {
  stop(
    "Contigs in the annotation missing from the genome FASTA: ",
    str_c(head(missing_chroms, 5), collapse = ", "),
    call. = FALSE
  )
}

message("# Extracting the UTR sequences...")
# Join the blocks (genomic order), then reverse-complement for minus-strand transcripts
utr_seqs <- pmap(
  bed12,
  function(chrom, chrom_start, strand, block_sizes, block_starts, ...) {
    sizes <- as.integer(str_split_1(block_sizes, ","))
    starts <- chrom_start + as.integer(str_split_1(block_starts, ","))
    sizes <- head(sizes, -1) # Trailing comma
    starts <- head(starts, -1)
    seq <- Views(genome[[chrom]], start = starts + 1L, width = sizes) |>
      as("DNAStringSet") |>
      unlist(use.names = FALSE)
    if (strand == "-") reverseComplement(seq) else seq
  }
) |>
  DNAStringSet()
names(utr_seqs) <- bed12$name

writeXStringSet(utr_seqs, fasta_out)
message("Wrote UTR FASTA: ", fasta_out)

# TARGETSCAN TABLE -------------------------------------------------------------
if (!is.null(targetscan_out)) {
  tibble(
    tx_id = names(utr_seqs),
    species_id = args$species_id,
    seq = toupper(as.character(utr_seqs))
  ) |>
    write_tsv(targetscan_out, col_names = FALSE)
  message("Wrote TargetScan UTR table: ", targetscan_out)
}

message("\n# Done")
