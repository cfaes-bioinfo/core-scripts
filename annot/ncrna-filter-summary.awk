# Turn the tallies that ncrna-filter-decide.awk wrote to stderr into the
# human-readable summary block for the log.
#
# Input lines are '#TOTAL', '#REASON' and '#FAMILY' records. The per-family
# ranking tables are left to the caller, which sorts them.
#
# Usage: awk -f ncrna-filter-summary.awk summary.txt

BEGIN { FS = "\t" }

$1 == "#TOTAL"  { tot[$2] = $3 }
$1 == "#REASON" { why[$2] = $3 }
$1 == "#FAMILY" { fam_in[$2] = $3; if ($4 > 0) fam_keep[$2] = $4 }

END {
    n_in = tot["keep"] + tot["drop"]
    if (n_in == 0) {
        print "  No hits were tallied - the decide step wrote nothing"
        exit
    }
    printf "  Hits in:                                %d\n", n_in
    printf "  Hits kept:                              %d (%.1f%%)\n", tot["keep"], 100 * tot["keep"] / n_in
    printf "  Hits dropped:                           %d (%.1f%%)\n", tot["drop"], 100 * tot["drop"] / n_in
    printf "\n  Hits per rule:\n"
    for (r in why) printf "    %-40s %7d\n", r, why[r]
    printf "\n  Families: %d in, %d with at least one hit kept\n",
           length(fam_in), length(fam_keep)
    printf "\n  Ten families losing the most hits:\n"
}
