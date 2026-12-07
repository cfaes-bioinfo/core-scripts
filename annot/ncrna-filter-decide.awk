# Decide which cmscan ncRNA hits to keep, and write the two output GFF3s.
#
# Hits are numbered 'ncrna_NNNNNN' in file order, as in the BED file made by
# ncrna-filter.sh, so the repeat overlaps can be joined on that ID.
#
# A hit is dropped when its Rfam family matches -v drop_regex, or when at least
# -v te_frac of its span overlaps a classified TE. Overlap with the 'Unknown'
# repeat class is reported but does not drop a hit.
#
# Writes the per-hit report to stdout and the tallies to stderr.
#
# Usage: awk -v drop_regex='rRNA|^tRNA' -v te_frac=0.50 \
#            -v ovl_class=ovl_classified.tsv -v ovl_unk=ovl_unknown.tsv \
#            -v filt_gff=out.filtered.gff3 -v full_gff=out.full.gff3 \
#            -f ncrna-filter-decide.awk in.gff3 > report.tsv 2> summary.txt

BEGIN {
    FS = "\t"; OFS = "\t"
    while ((getline line < ovl_class) > 0) { split(line, fld, "\t"); ocls[fld[1]] = fld[2] }
    while ((getline line < ovl_unk)   > 0) { split(line, fld, "\t"); ounk[fld[1]] = fld[2] }
    print "hit_id", "seqid", "start", "end", "family", "span",
          "frac_classified", "frac_unknown", "decision", "reason"
    print "##gff-version 3" > filt_gff
    print "##gff-version 3" > full_gff
}

/^#/ { next }
NF < 9 { next }

{
    n++
    hit = sprintf("ncrna_%06d", n)
    fam = $3
    span = $5 - $4 + 1
    fc = (hit in ocls) ? ocls[hit] / span : 0
    fu = (hit in ounk) ? ounk[hit] / span : 0
    if (fc > 1) fc = 1
    if (fu > 1) fu = 1

    if (fam ~ drop_regex) {
        dec = "drop"; reason = "redundant_with_dedicated_tool"
    } else if (fc >= te_frac) {
        dec = "drop"; reason = "classified_TE_overlap_ge_te_frac"
    } else {
        dec = "keep"; reason = "-"
    }

    # Rebuild the attribute column, keeping whatever was already there
    at = $9
    sub(/;$/, "", at)
    extra = sprintf("ID=%s;rfam_family=%s;frac_classified_te=%.3f;frac_unknown_repeat=%.3f",
                    hit, fam, fc, fu)
    full_attr = extra ";" at ";filter=" (dec == "keep" ? "keep" : reason)

    line = $1 OFS $2 OFS $3 OFS $4 OFS $5 OFS $6 OFS $7 OFS $8 OFS full_attr
    print line > full_gff
    if (dec == "keep") print line > filt_gff

    print hit, $1, $4, $5, fam, span, sprintf("%.3f", fc), sprintf("%.3f", fu),
          dec, reason
    tot[dec]++
    why[reason]++
    fam_in[fam]++
    if (dec == "keep") fam_keep[fam]++
}

END {
    # NOTE: not "fld" - that name is already the split() array used in BEGIN
    for (fm in fam_in)
        printf "#FAMILY\t%s\t%d\t%d\n", fm, fam_in[fm], fam_keep[fm] + 0 > "/dev/stderr"
    printf "#TOTAL\tkeep\t%d\n", tot["keep"] + 0 > "/dev/stderr"
    printf "#TOTAL\tdrop\t%d\n", tot["drop"] + 0 > "/dev/stderr"
    for (r in why) printf "#REASON\t%s\t%d\n", r, why[r] > "/dev/stderr"
}
