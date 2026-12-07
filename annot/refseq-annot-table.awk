#!/usr/bin/env -S awk -f
# ==============================================================================
# refseq-annot-table.awk
#
# Make a table from a RefSeq GFF with the gene symbol, product name and NCBI
# GeneID of each protein, for annotation transfer by reciprocal best hits.
# rbh.py joins on column 1, the protein accession, which is also the FASTA
# header ID in the matching protein.faa.
#
# The symbol_type column separates real symbols from the LOC<GeneID>
# placeholders that NCBI uses for loci without a named ortholog. Placeholders
# should not be transferred as gene symbols, but their product names can be.
#
# Usage:
#   awk -f refseq-annot-table.awk GCF_040054535.1.gff > refseq-annot.tsv
#
# Output (tab-separated, with a header line):
#   1 protein_id        e.g. XP_068171838.1
#   2 transcript_id     e.g. XM_068315737.1
#   3 geneid            NCBI GeneID, digits only
#   4 symbol            gene= from the CDS line
#   5 symbol_type       named | LOC  (LOC = placeholder, do not transfer)
#   6 product           product= from the CDS line
#   7 gene_description  description= from the gene line, if any
#   8 gene_biotype      gene_biotype= from the gene line, if any
# ==============================================================================

function urldecode(str) {
    # GFF3 requires these to be escaped inside attribute values. Decode %25
    # last, so that a literal percent sign cannot turn into a second escape.
    gsub(/%3B/, ";", str); gsub(/%3b/, ";", str)
    gsub(/%3D/, "=", str); gsub(/%3d/, "=", str)
    gsub(/%26/, "\\&", str)
    gsub(/%2C/, ",", str); gsub(/%2c/, ",", str)
    gsub(/%09/, " ", str)
    gsub(/%25/, "%", str)
    return str
}

function attr(attrs, key,    n, i, parts, out) {
    # Return the value of one attribute, or "" if it is absent. Split on ";"
    # rather than regex-matching the whole string, so that a key which is a
    # prefix of another (gene vs gene_biotype) cannot be picked up by mistake.
    n = split(attrs, parts, /;/)
    for (i = 1; i <= n; i++) {
        if (index(parts[i], key "=") == 1) {
            out = substr(parts[i], length(key) + 2)
            return urldecode(out)
        }
    }
    return ""
}

BEGIN {
    FS = OFS = "\t"
    print "protein_id", "transcript_id", "geneid", "symbol", "symbol_type",
          "product", "gene_description", "gene_biotype"
}

/^#/ { next }

$3 == "gene" || $3 == "pseudogene" {
    geneid = attr($9, "Dbxref")
    sub(/^.*GeneID:/, "", geneid)
    sub(/[,;].*$/, "", geneid)
    if (geneid != "") {
        descr[geneid] = attr($9, "description")
        biotype[geneid] = attr($9, "gene_biotype")
    }
    next
}

$3 == "CDS" {
    prot = attr($9, "protein_id")
    if (prot == "" || (prot in seen)) next     # Multi-exon CDS: one row per protein
    seen[prot] = 1

    tx = attr($9, "Parent")
    sub(/^rna-/, "", tx)

    geneid = attr($9, "Dbxref")
    sub(/^.*GeneID:/, "", geneid)
    sub(/[,;].*$/, "", geneid)

    symbol = attr($9, "gene")
    # NCBI placeholder symbols are the literal string LOC followed by the GeneID
    stype = (symbol == "LOC" geneid) ? "LOC" : "named"

    print prot, tx, geneid, symbol, stype, attr($9, "product"),
          descr[geneid], biotype[geneid]
}
