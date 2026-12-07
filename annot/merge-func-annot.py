#!/usr/bin/env python3
"""Combine functional annotation evidence into gene symbols, product names,
GO terms and cross-references, and add them to the release annotation.

Evidence:

  reciprocal best hits   The only source of gene symbols, and only from RBH
  (rbh.py)               pairs that align over most of both proteins. Product
                         names can also come from one-way best hits.

  eggNOG-mapper          GO terms, KEGG, PFAM, EC and COG categories. v3 has no
                         'Description' column, so it gives no product names.
                         'Preferred_name' is recorded but by default not used
                         as a symbol, since it is usually the mammalian form.

  InterProScan           Domains, InterPro/PFAM cross-references and GO terms.
                         Named domains are the last fallback for a product name
                         ('<X> domain-containing protein', as NCBI uses).

  AntiFam (via IPS)      A hit indicates a spurious protein. These are listed
                         in the report.

Rules:

  - Placeholder names ('uncharacterized protein LOC...', 'hypothetical
    protein', NCBI 'LOC' and ZFIN 'zgc:'/'si:' symbols) are not transferred.
    Other placeholder symbols, such as FlyBase 'CG' IDs, can be added with
    --placeholder_symbol.
  - Each gene symbol is used only once. When several genes get the same symbol
    (e.g. paralogs from a genome duplication), only the gene with the best
    support keeps it; the others keep only the product name.
  - RefSeq isoform suffixes ('isoform X2', and FlyBase's 'isoform A') and the
    'LOW QUALITY PROTEIN:' prefix are removed from product names.

Outputs: a per-transcript table with each source's contribution, a per-gene
table, the release GFF3 with annotation added, a GFF3 with only the attributes
and cross-reference databases that INSDC accepts, and a report.

With --protein_list instead of --gff, the rules are applied to a list of
proteins and only the tables are written. This is used to evaluate the
transfer on a proteome with known annotation (eval-func-transfer.py).
"""

import argparse
import gzip
import re
import sys
from collections import Counter, defaultdict

# ==============================================================================
#                                  CONSTANTS
# ==============================================================================
# Product names that mean "the donor has no name for this either"
PLACEHOLDER_PRODUCT = [
    re.compile(p, re.I) for p in (
        r"^(putative\s+)?uncharacteri[sz]ed\b",
        r"^hypothetical\b",
        r"^unnamed protein product$",
        r"^predicted protein$",
        r"^novel protein\b",
        r"^unknown\b",
        r"^protein of unknown function\b",
        r"^(uncharacteri[sz]ed\s+)?protein\s+(LOC\d+|C\d+orf\d+|[A-Z]{2,4}\d{3,})$",
        r"^(cDNA|clone|EST)\b",
        r"^open reading frame\b",
        r"^whole genome shotgun sequence$",
        # A bare accession or clone name is an identifier, not a product
        r"^[A-Z]{1,3}\d{4,}(\.\d+)?$",
        r"^(si|zgc|wu|im|sb|hu|xx|id|fj|fb|fc|fe|fk):\S+$",
    )
]

# Symbols that are placeholders rather than names. LOC<digits> is NCBI's, the
# 'clone:name' forms are ZFIN's for a locus that has no named ortholog yet.
PLACEHOLDER_SYMBOL = [
    re.compile(p) for p in (
        r"^LOC\d+$",
        r"^(si|zgc|wu|im|sb|hu|xx|id|fj|fb|fc|fe|fk):\S+$",
        r"^C\d+H\d+orf\d+$",       # 'chromosome N open reading frame' placeholders
        r"^[A-Z]{2}\d{6,}(\.\d+)?$",   # raw EMBL/GenBank clone accessions
        r"^ENS[A-Z]*[GTP]\d+",
        r"^\d+$",
    )
]

# InterProScan analyses that describe a property, not a named family or domain,
# so they can never contribute a product name
# (InterProScan 5 and 6 names: 6 renamed some, e.g. 'MobiDBLite' -> 'MobiDB-lite')
IPS_UNNAMED_ANALYSES = {"MobiDBLite", "MobiDB-lite", "Coils", "COILS", "SignalP",
                        "SignalP_EUK", "SignalP-Euk", "SignalP-Prok",
                        "SignalP_GRAM_POSITIVE", "SignalP_GRAM_NEGATIVE",
                        "TMHMM", "DeepTMHMM", "DeepTMHMM2", "TMbed", "Phobius",
                        "AntiFam"}

# The cross-reference databases INSDC accepts in /db_xref. Anything else is
# fine in the full GFF3 but is dropped from the submission-safe one.
SUBMISSION_DBS = {"InterPro", "PFAM", "UniProtKB/Swiss-Prot", "UniProtKB/TrEMBL"}

# Attributes the submission-safe GFF3 keeps. Everything else is either ours
# (orig_id, func_*), a GENCODE convention NCBI does not use (tag), or a score
# that belongs in the report (evalue).
SUBMISSION_ATTRS = ("ID", "Parent", "Name", "gene", "gene_biotype", "product",
                    "Dbxref", "ec_number", "anticodon", "ncrna_class", "note")

# tRNAscan-SE isotypes whose spelling is not the amino-acid name INSDC wants
# in a /product: 'iMet'/'fMet' are the initiator tRNAs and 'SeC' is
# selenocysteine. table2asn checks a tRNA /product against the amino-acid
# names, so the isotype is translated and recorded in a note instead.
TRNA_ISOTYPE_PRODUCT = {
    "iMet": ("tRNA-Met", "initiator methionine tRNA"),
    "fMet": ("tRNA-Met", "initiator methionine tRNA"),
    "SeC": ("tRNA-Sec", "selenocysteine tRNA"),
}

# A qualifier that belongs in the location rather than in the name. barrnap
# appends it to the product of a truncated rRNA.
PARTIAL_SUFFIX = re.compile(r"[\s,;]*\((?:partial|fragment)\)\s*$", re.I)

# Feature types that get a product built from their family name, when
# --ncrna_products is on. INSDC requires a /product on these.
NCRNA_PRODUCT_WORD = {
    "miRNA": "microRNA",
    "snRNA": "small nuclear RNA",
    "snoRNA": "small nucleolar RNA",
    "SRP_RNA": "signal recognition particle RNA",
    "RNase_P_RNA": "RNase P RNA",
    "RNase_MRP_RNA": "RNase MRP RNA",
    "telomerase_RNA": "telomerase RNA",
    "vault_RNA": "vault RNA",
    "Y_RNA": "Y RNA",
    "ribozyme": "ribozyme",
    "lnc_RNA": "long non-coding RNA",
    "ncRNA": "non-coding RNA",
}

CODING_BIOTYPE = "protein_coding"
NO_NAME = "hypothetical protein"     # NCBI's own wording for "we do not know"


# ==============================================================================
#                              GENERIC HELPERS
# ==============================================================================
def smart_open(path):
    """Open a plain or gzipped text file."""
    if str(path).endswith(".gz"):
        return gzip.open(path, "rt")
    return open(path)


def escape(value):
    """Escape the characters GFF3 reserves inside an attribute value."""
    out = str(value)
    for char, code in (("%", "%25"), (";", "%3B"), ("=", "%3D"),
                       ("&", "%26"), (",", "%2C"), ("\t", "%09")):
        out = out.replace(char, code)
    return out


def unescape(value):
    """Reverse escape(). %25 last, so a literal percent cannot be re-read."""
    out = str(value)
    for code, char in (("%3B", ";"), ("%3D", "="), ("%26", "&"),
                       ("%2C", ","), ("%09", "\t"), ("%25", "%")):
        out = out.replace(code, char).replace(code.lower(), char)
    return out


def parse_attrs(field):
    """GFF3 attribute column -> dict, values URL-decoded."""
    attrs = {}
    for part in field.rstrip(";").split(";"):
        part = part.strip()
        if not part or "=" not in part:
            continue
        key, _, value = part.partition("=")
        attrs[key] = unescape(value)
    return attrs


def fmt_attrs(attrs):
    """dict (insertion-ordered) -> GFF3 attribute column. A list value becomes
    a GFF3 multi-value: each element escaped, joined with the reserved comma."""
    out = []
    for key, value in attrs.items():
        if value in (None, "", []):
            continue
        if isinstance(value, (list, tuple)):
            out.append(f"{key}=" + ",".join(escape(v) for v in value))
        else:
            out.append(f"{key}={escape(value)}")
    return ";".join(out)


def read_tsv(path, required=()):
    """Yield rows of a headed TSV as dicts, checking for the columns we need."""
    with smart_open(path) as fh:
        header = None
        for line in fh:
            if header is None:
                header = line.rstrip("\n").lstrip("#").split("\t")
                missing = [c for c in required if c not in header]
                if missing:
                    sys.exit(f"ERROR: {path} is missing column(s) "
                             f"{', '.join(missing)}\n  header: {header}")
                continue
            if not line.strip():
                continue
            fields = line.rstrip("\n").split("\t")
            fields += [""] * (len(header) - len(fields))
            yield dict(zip(header, fields))


# ==============================================================================
#                           NAME CLEANING AND CHECKING
# ==============================================================================
# 'isoform X2' (RefSeq), 'isoform 2', and 'isoform A' / 'isoform AB' (FlyBase).
# Case-sensitive, so that a product ending in e.g. 'isoform alpha' is kept.
ISOFORM_SUFFIX = re.compile(r"[,;]?\s+isoform\s+(?:[A-Za-z]?\d+\w*|[A-Z]{1,2})$")
LOW_QUALITY = re.compile(r"^LOW QUALITY PROTEIN:\s*", re.I)
DOMAIN_DESCR = re.compile(r"^(.*?)\s+domains?$", re.I)


def clean_product(name):
    """Normalise a donor product name, or return None if it is a placeholder.

    The isoform suffix is RefSeq's numbering of RefSeq's own transcripts and
    means nothing on ours, so it goes. Trailing periods and doubled whitespace
    are what NCBI's own name checks complain about.
    """
    if not name:
        return None
    name = LOW_QUALITY.sub("", name.strip())
    name = ISOFORM_SUFFIX.sub("", name)
    name = re.sub(r"\s+", " ", name).strip().rstrip(".").strip()
    if not name or len(name) < 3:
        return None
    for pattern in PLACEHOLDER_PRODUCT:
        if pattern.search(name):
            return None
    return name


def is_placeholder_symbol(symbol):
    if not symbol or len(symbol) > 30:
        return True
    return any(p.match(symbol) for p in PLACEHOLDER_SYMBOL)


def domain_product(descr):
    """'PDZ domain' -> 'PDZ domain-containing protein', else None.

    Only descriptions that END in 'domain' are used. That excludes
    '... domain superfamily' and mid-string mentions, which would otherwise
    produce names like 'X domain superfamily domain-containing protein'.
    """
    if not descr or "superfamily" in descr.lower():
        return None
    match = DOMAIN_DESCR.match(descr.strip())
    if not match:
        return None
    stem = match.group(1).strip()
    if len(stem) < 2 or is_placeholder_symbol(stem):
        return None
    return f"{stem} domain-containing protein"


# ==============================================================================
#                                EVIDENCE READERS
# ==============================================================================
SPROT_HEADER = re.compile(
    r"^(?:sp|tr)\|(?P<acc>[^|]+)\|(?P<entry>\S+)\s+(?P<descr>.*?)"
    r"(?:\s+OS=(?P<os>.*?))?(?:\s+OX=\S+)?(?:\s+GN=(?P<gn>\S+))?"
    r"(?:\s+PE=\S+)?(?:\s+SV=\S+)?$")


def parse_sprot_title(stitle):
    """UniProt FASTA header -> (accession, description, gene symbol, species).

    Header: sp|P12345|NAME_SPECIES Full name OS=... OX=... GN=... PE=. SV=.
    Returns (None, None, None, None) for anything that is not a UniProt header,
    so the same code path can handle a donor whose FASTA is plain.
    """
    match = SPROT_HEADER.match(stitle.strip())
    if not match:
        return None, None, None, None
    descr = match.group("descr") or ""
    # Swiss-Prot puts recommended-name qualifiers in the description; the
    # leading name is the product, the rest is detail we do not carry over
    descr = re.split(r"\s+\(?(?:Fragment|EC \d)", descr)[0]
    return (match.group("acc"), descr.strip(),
            match.group("gn"), match.group("os"))


class Donor:
    """One donor proteome: its RBH table, and where its names come from."""

    def __init__(self, label, rbh_path, annot_path=None):
        self.label = label
        self.rbh_path = rbh_path
        self.annot_path = annot_path
        self.hits = {}       # our protein -> hit dict
        self.annot = {}      # donor protein -> {symbol, symbol_type, product}
        self.from_sprot_title = annot_path is None

    def load(self):
        for row in read_tsv(self.rbh_path,
                            required=("query", "subject", "tier", "pident",
                                      "qcov", "scov", "bitscore")):
            self.hits[row["query"]] = {
                "subject": row["subject"],
                "tier": row["tier"],
                "pident": float(row["pident"] or 0),
                "qcov": float(row["qcov"] or 0),
                "scov": float(row["scov"] or 0),
                "bitscore": float(row["bitscore"] or 0),
                "stitle": row.get("stitle", ""),
            }
        if self.annot_path:
            for row in read_tsv(self.annot_path,
                                required=("protein_id", "symbol", "product")):
                self.annot[row["protein_id"]] = row
        return self

    def evidence(self, query):
        """What this donor offers for one of our proteins, or None.

        Returns a dict with the raw donor values plus the cleaned ones, so the
        output table can show both what the donor said and what we kept.
        """
        hit = self.hits.get(query)
        if hit is None:
            return None
        out = dict(hit)
        out["donor"] = self.label
        out["symbol_raw"] = out["product_raw"] = out["xref"] = ""
        if self.from_sprot_title:
            acc, descr, gene, species = parse_sprot_title(hit["stitle"])
            out["symbol_raw"] = gene or ""
            out["product_raw"] = descr or ""
            out["species"] = species or ""
            if acc:
                # Whether the entry is Swiss-Prot or TrEMBL decides the
                # database name INSDC wants in the cross-reference
                db = ("UniProtKB/Swiss-Prot" if hit["stitle"].startswith("sp|")
                      else "UniProtKB/TrEMBL")
                out["xref"] = f"{db}:{acc}"
        else:
            row = self.annot.get(hit["subject"])
            if row is None:
                out["species"] = ""
            else:
                out["symbol_raw"] = row["symbol"] if row.get("symbol_type") != "LOC" else ""
                out["product_raw"] = row["product"] or row.get("gene_description", "")
                out["species"] = ""
        out["symbol"] = ("" if is_placeholder_symbol(out["symbol_raw"])
                         else out["symbol_raw"])
        out["product"] = clean_product(out["product_raw"]) or ""
        return out


# The 13 annotation fields of an emapper annotations file, in the order the
# 'annotation_confidence' string encodes them (eggNOG-mapper v3
# ANNOTATIONS_HEADER). Position matters: the confidence for a field is the
# character at its index.
EGGNOG_CONF_FIELDS = ("Preferred_name", "GOs", "EC", "KEGG_ko", "KEGG_Pathway",
                      "KEGG_Module", "KEGG_Reaction", "KEGG_rclass", "BRITE",
                      "KEGG_TC", "CAZy", "BiGG_Reaction", "PFAMs")
CONF_RANK = {"h": 0, "m": 1, "l": 2}


def read_eggnog(path, min_conf):
    """emapper annotations -> {query: {field: value}}, confidence-filtered.

    Columns are found by header NAME, never by position: v3 writes 22 columns
    where v2.1.x wrote 21 or 25, and it dropped the 'Description' column
    entirely. A positional parser would silently read the wrong field.

    Per-field confidence comes from the fixed-width 'annotation_confidence'
    string (one character per field, in EGGNOG_CONF_FIELDS order: h/m/l, or '-'
    when the tool recorded none). Fields worse than --eggnog_min_conf are
    dropped. A '-' is unknown rather than bad, so it is kept and counted.
    """
    max_rank = CONF_RANK[min_conf]
    wanted = ("Preferred_name", "GOs", "EC", "KEGG_ko", "KEGG_Pathway", "PFAMs",
              "COG_category", "eggNOG_OGs", "Description", "seed_ortholog",
              "evalue", "score", "tax_ceiling")
    out, dropped_go = {}, {}
    stats = Counter()
    header = None
    with smart_open(path) as fh:
        for line in fh:
            if line.startswith("#"):
                # The header is the comment line whose first field is '#query'
                first = line.rstrip("\n").split("\t")[0]
                if first in ("#query", "#query_name"):
                    header = [c.lstrip("#") for c in line.rstrip("\n").split("\t")]
                continue
            if header is None:
                sys.exit(f"ERROR: no '#query' header line in {path} - was it "
                         "written with --no_file_comments?")
            fields = line.rstrip("\n").split("\t")
            fields += [""] * (len(header) - len(fields))
            row = dict(zip(header, fields))
            query = row.get("query") or row.get("query_name")
            if not query:
                continue
            conf = row.get("annotation_confidence", "")
            keep = {}
            for name in wanted:
                value = row.get(name, "")
                if value in ("", "-"):
                    continue
                if name in EGGNOG_CONF_FIELDS and conf:
                    idx = EGGNOG_CONF_FIELDS.index(name)
                    char = conf[idx] if idx < len(conf) else "-"
                    if char in CONF_RANK and CONF_RANK[char] > max_rank:
                        stats[f"dropped_{name}_conf_{char}"] += 1
                        # Keep the discarded GO, so the report can say what the
                        # threshold cost rather than only how often it fired
                        if name == "GOs":
                            dropped_go[query] = set(GO_ID.findall(value))
                        continue
                    stats[f"kept_{name}_conf_{char}"] += 1
                keep[name] = value
            out[query] = keep
            stats["queries"] += 1
    if not out:
        sys.exit(f"ERROR: no annotations parsed from {path}")
    return out, stats, dropped_go


GO_ID = re.compile(r"GO:\d{7}")
PFAM_ACC = re.compile(r"^PF\d{5}$")


def read_ips(path):
    """InterProScan TSV -> {protein: {ipr, pfam, go, antifam, domains}}.

    Columns (no header): 1 protein, 2 md5, 3 length, 4 analysis, 5 signature,
    6 signature description, 7 start, 8 stop, 9 e-value, 10 status, 11 date,
    12 InterPro accession, 13 InterPro description, 14 GO, 15 pathways.
    The last four are only present when the run had --iprlookup/--goterms/
    --pathways, which interproscan.sh and interproscan6.sh always pass.
    InterProScan 6 writes the same columns, with GO sources in parentheses.
    """
    out = defaultdict(lambda: {"ipr": {}, "pfam": set(), "go": set(),
                               "antifam": [], "domains": [], "n_match": 0})
    with smart_open(path) as fh:
        for line in fh:
            if not line.strip() or line.startswith("#"):
                continue
            f = line.rstrip("\n").split("\t")
            if len(f) < 11:
                continue
            protein, analysis, sig, sig_descr = f[0], f[3], f[4], f[5]
            rec = out[protein]
            rec["n_match"] += 1
            if analysis == "AntiFam":
                rec["antifam"].append(sig)
                continue
            if analysis in ("Pfam", "PFAM") and sig.startswith("PF"):
                rec["pfam"].add(sig.split(".")[0])
            ipr = f[11] if len(f) > 11 else "-"
            ipr_descr = f[12] if len(f) > 12 else ""
            if ipr and ipr.startswith("IPR"):
                rec["ipr"][ipr] = ipr_descr
            if len(f) > 13:
                rec["go"].update(GO_ID.findall(f[13]))
            # Keep what could become a '<X> domain-containing protein' name.
            # Ranked on aligned length: the domain that covers most of the
            # protein is the one worth naming it after.
            if analysis not in IPS_UNNAMED_ANALYSES:
                try:
                    span = abs(int(f[7]) - int(f[6])) + 1
                except ValueError:
                    span = 0
                for descr in (ipr_descr, sig_descr):
                    name = domain_product(descr)
                    if name:
                        rec["domains"].append((span, name, ipr if ipr.startswith("IPR") else sig))
                        break
    if not out:
        sys.exit(f"ERROR: no matches parsed from {path}")
    return out


def read_gff_relations(path):
    """One pass for the structure: transcript -> gene, gene -> biotype/type."""
    tx2gene, gene_biotype, tx_type, gene_txs = {}, {}, {}, defaultdict(list)
    with smart_open(path) as fh:
        for line in fh:
            if line.startswith("#") or not line.strip():
                continue
            f = line.rstrip("\n").split("\t")
            if len(f) < 9:
                continue
            attrs = parse_attrs(f[8])
            fid, parent = attrs.get("ID"), attrs.get("Parent")
            if f[2] == "gene":
                gene_biotype[fid] = attrs.get("gene_biotype", "")
            elif fid and parent in gene_biotype:
                # A feature whose parent is a gene is a transcript. exon and
                # CDS lines point at the transcript instead, so they miss this.
                tx2gene[fid] = parent
                tx_type[fid] = f[2]
                gene_txs[parent].append(fid)
    if not gene_biotype:
        sys.exit(f"ERROR: no gene features found in {path}")
    return tx2gene, gene_biotype, tx_type, gene_txs


def read_protein_list(path):
    """protein[<TAB>gene] per line -> the same structures as read_gff_relations.

    Used to apply these rules to a proteome that has no GFF here, which is how
    the transfer is validated against known symbols.
    """
    tx2gene, gene_biotype, tx_type, gene_txs = {}, {}, {}, defaultdict(list)
    with smart_open(path) as fh:
        for line in fh:
            if not line.strip() or line.startswith("#"):
                continue
            f = line.rstrip("\n").split("\t")
            protein = f[0]
            gene = f[1] if len(f) > 1 and f[1] else protein
            tx2gene[protein] = gene
            tx_type[protein] = "mRNA"
            gene_txs[gene].append(protein)
            gene_biotype[gene] = CODING_BIOTYPE
    if not tx2gene:
        sys.exit(f"ERROR: no proteins read from {path}")
    return tx2gene, gene_biotype, tx_type, gene_txs


# ==============================================================================
#                              THE DECISIONS
# ==============================================================================
def decide(tx2gene, gene_biotype, tx_type, gene_txs, donors, symbol_donors,
           eggnog, ips, args):
    """Turn the evidence into one symbol per gene and one product per transcript.

    Two passes over the genes: the first collects each transcript's evidence and
    picks the gene's best-supported candidate, the second resolves symbols that
    two genes both claim.
    """
    product_tiers = set(args.product_tiers.split(","))
    tx_annot, gene_annot = {}, {}
    stats = Counter()

    for tx, gene in tx2gene.items():
        if gene_biotype.get(gene) != CODING_BIOTYPE:
            continue
        rec = {"gene": gene, "type": tx_type.get(tx, "mRNA"), "donors": {}}

        # ---- collect every donor's evidence first, then decide
        xrefs = []
        for donor in donors:
            ev = donor.evidence(tx)
            if ev is None:
                continue
            rec["donors"][donor.label] = ev
            if ev["xref"]:
                xrefs.append(ev["xref"])

        # A product name: reciprocal hits first, then one-way hits, and within
        # each the donor order given on the command line. Tier beats donor
        # order deliberately - a reciprocal hit to the second-choice donor is
        # better evidence than a one-way hit to the first.
        product = product_source = ""
        product_rank = (9, 9)
        tier_order = ["RBH"] + [t for t in ("forward_best",) if t in product_tiers]
        for tier_rank, tier in enumerate(tier_order):
            if tier not in product_tiers:
                continue
            for donor_rank, donor in enumerate(donors):
                ev = rec["donors"].get(donor.label)
                if ev and ev["tier"] == tier and ev["product"]:
                    product, product_source = ev["product"], f"{donor.label}:{tier}"
                    product_rank = (tier_rank, donor_rank)
                    break
            if product:
                break

        # A symbol is a claim of identity, not a description: RBH only, and the
        # alignment has to cover most of BOTH proteins rather than one domain
        symbol = symbol_source = ""
        symbol_rank = len(donors) + 1
        symbol_score = 0.0
        for donor_rank, label in enumerate(symbol_donors):
            ev = rec["donors"].get(label)
            if (ev and ev["symbol"] and ev["tier"] == "RBH"
                    and ev["pident"] >= args.symbol_min_pident
                    and ev["qcov"] >= args.symbol_min_cov
                    and ev["scov"] >= args.symbol_min_cov):
                symbol = ev["symbol"]
                symbol_source = f"{label}:RBH"
                symbol_rank = donor_rank
                symbol_score = ev["bitscore"]
                break

        # ---- eggNOG: GO/KEGG/EC/PFAM, and a recorded-but-unused symbol
        egg = eggnog.get(tx, {})
        go = set(GO_ID.findall(egg.get("GOs", "")))
        ec = [e for e in egg.get("EC", "").split(",") if e and e != "-"]
        pfam = {p.strip() for p in egg.get("PFAMs", "").split(",")
                if p.strip() and p.strip() != "-"}
        if not symbol and args.eggnog_symbols and egg.get("Preferred_name"):
            candidate = egg["Preferred_name"]
            if not is_placeholder_symbol(candidate):
                symbol = candidate
                symbol_source = "eggnog:Preferred_name"
                symbol_rank = len(donors) + 1

        # eggNOG v3 dropped the 'Description' column, so this only ever fires
        # on output from the 2.1.x line, and only when asked for
        if not product and args.eggnog_products and egg.get("Description"):
            candidate = clean_product(egg["Description"])
            if candidate:
                product, product_source = candidate, "eggnog:Description"
                product_rank = (7, 0)

        # ---- InterProScan: xrefs, a second GO set, and the fallback name
        hit = ips.get(tx)
        ipr, ips_pfam, ips_go, antifam, domains = {}, set(), set(), [], []
        if hit:
            ipr, ips_pfam, ips_go = hit["ipr"], hit["pfam"], hit["go"]
            antifam, domains = hit["antifam"], hit["domains"]
        go |= ips_go
        if not product and domains and not args.no_domain_products:
            # Widest-covering named domain wins
            span, name, acc = max(domains, key=lambda d: d[0])
            product = name
            product_source = f"interpro:{acc}"
            product_rank = (8, 0)

        # PFAM comes from both tools, but not in the same vocabulary.
        # InterProScan reports the accession of a model it aligned to OUR
        # protein ('PF00063'). eggNOG reports the models held by the
        # orthologous group, named and, since v3, carrying the coordinates they
        # occupy in the SEED ORTHOLOG ('Myosin_head_84_761') - donor
        # coordinates, which say nothing about our protein, in the same way
        # RefSeq's isoform numbering does not. Only an accession can be a
        # cross-reference, so the two are kept in separate columns and only the
        # accessions are counted as a PFAM domain on our protein.
        pfam_acc = sorted(p for p in ips_pfam | pfam if PFAM_ACC.match(p))
        pfam_eggnog = sorted(pfam)
        for acc in sorted(ipr):
            xrefs.append(f"InterPro:{acc}")
        for acc in pfam_acc:
            xrefs.append(f"PFAM:{acc}")

        rec.update({
            "product": product, "product_source": product_source,
            "product_rank": product_rank,
            "symbol": symbol, "symbol_source": symbol_source,
            "symbol_rank": symbol_rank, "symbol_score": symbol_score,
            "go": sorted(go), "ec": ec, "pfam": pfam_acc,
            "pfam_eggnog": pfam_eggnog, "ipr": ipr,
            "xrefs": xrefs, "antifam": antifam,
            "kegg_ko": egg.get("KEGG_ko", ""),
            "kegg_pathway": egg.get("KEGG_Pathway", ""),
            "cog": egg.get("COG_category", ""),
            "eggnog_ogs": egg.get("eggNOG_OGs", ""),
            "eggnog_name": egg.get("Preferred_name", ""),
            "eggnog_seed": egg.get("seed_ortholog", ""),
            "eggnog_descr": egg.get("Description", ""),
            "n_ips_match": hit["n_match"] if hit else 0,
        })
        tx_annot[tx] = rec

    # ---- gene level: the best-supported transcript speaks for the gene
    for gene, txs in gene_txs.items():
        if gene_biotype.get(gene) != CODING_BIOTYPE:
            continue
        mine = [tx_annot[t] for t in txs if t in tx_annot]
        if not mine:
            continue
        with_symbol = [r for r in mine if r["symbol"]]
        best_symbol = (min(with_symbol,
                           key=lambda r: (r["symbol_rank"], -r["symbol_score"]))
                       if with_symbol else None)
        with_product = [r for r in mine if r["product"]]
        # Same precedence as the product itself: the first source in the chain
        # that produced a name, then the strongest hit within it
        best_product = (min(with_product,
                            key=lambda r: (r["product_rank"],
                                           -max((e["bitscore"] for e in r["donors"].values()),
                                                default=0.0)))
                        if with_product else None)
        gene_annot[gene] = {
            "biotype": gene_biotype[gene],
            "n_tx": len(txs),
            "symbol": best_symbol["symbol"] if best_symbol else "",
            "symbol_source": best_symbol["symbol_source"] if best_symbol else "",
            "symbol_rank": best_symbol["symbol_rank"] if best_symbol else 99,
            "symbol_score": best_symbol["symbol_score"] if best_symbol else 0.0,
            "symbol_status": "assigned" if best_symbol else "none",
            "symbol_collision_with": "",
            "product": best_product["product"] if best_product else NO_NAME,
            "product_source": (best_product["product_source"] if best_product
                               else "none"),
            "n_go": len({g for r in mine for g in r["go"]}),
            "antifam": sorted({a for r in mine for a in r["antifam"]}),
        }

    # ---- one symbol, one gene
    claimed = defaultdict(list)
    for gene, rec in gene_annot.items():
        if rec["symbol"]:
            claimed[rec["symbol"]].append(gene)
    for symbol, genes in claimed.items():
        if len(genes) == 1:
            continue
        genes.sort(key=lambda g: (gene_annot[g]["symbol_rank"],
                                  -gene_annot[g]["symbol_score"], g))
        keeper = genes[0]
        stats["symbol_collisions"] += 1
        for gene in genes[1:]:
            gene_annot[gene]["symbol"] = ""
            gene_annot[gene]["symbol_status"] = "dropped_collision"
            gene_annot[gene]["symbol_collision_with"] = keeper
            stats["symbols_dropped_collision"] += 1

    # ---- transcript products: an isoform with no evidence of its own takes the
    # gene's name, which is what RefSeq does with its own isoforms
    for tx, rec in tx_annot.items():
        gene = gene_annot.get(rec["gene"])
        if gene is None:
            continue
        rec["gene_symbol"] = gene["symbol"]
        if not rec["product"]:
            rec["product"] = gene["product"]
            rec["product_source"] = ("inherited:" + gene["product_source"]
                                     if gene["product"] != NO_NAME else "none")
    return tx_annot, gene_annot, stats


# ==============================================================================
#                                  OUTPUTS
# ==============================================================================
def filter_xrefs(xrefs, submission):
    """Deduplicate cross-references, keeping order; drop what INSDC rejects."""
    out = []
    for xref in xrefs:
        db = xref.rsplit(":", 1)[0] if ":" in xref else xref
        if submission and db not in SUBMISSION_DBS:
            continue
        if xref not in out:
            out.append(xref)
    return out


def norm_words(text):
    """Fold to lower-case words, treating '_' and '-' as spaces.

    Rfam and tRNAscan-SE join words with underscores where a product name uses
    spaces, so 'Y_RNA' and 'Y RNA' have to compare equal.
    """
    return re.sub(r"[\s_-]+", " ", text.lower()).strip()


def ncrna_product(ftype, attrs):
    """A product (and optional note) for a non-coding transcript.

    INSDC requires a /product on tRNA and ncRNA features. tRNAscan-SE gives the
    isotype, and cmscan gives the Rfam family; the family name alone ('U2',
    'mir-430') is an identifier, so the class word is prefixed to make it a
    product name. Returns (product, note), either of which may be None; the
    note is only offered where the class word alone would lose information.
    """
    existing = attrs.get("product")
    if existing:
        # barrnap rRNAs already have a product, but it can carry a '(partial)'
        # qualifier. That is a statement about the location, not the name, and
        # NCBI's name checks flag 'partial' in a /product; how much of the
        # model aligned is already in the feature's own note.
        cleaned = PARTIAL_SUFFIX.sub("", existing).strip()
        return (cleaned, None) if cleaned != existing else (None, None)

    if ftype == "tRNA" and attrs.get("isotype"):
        isotype = attrs["isotype"]
        if isotype in ("Undet", "Sup"):
            return None, None
        # table2asn matches a tRNA /product against the amino-acid names, so
        # tRNAscan-SE's own spellings for the initiator and selenocysteine
        # tRNAs have to be translated; what they were is kept in the note
        if isotype in TRNA_ISOTYPE_PRODUCT:
            product, note = TRNA_ISOTYPE_PRODUCT[isotype]
            return product, note
        return f"tRNA-{isotype}", None

    family = attrs.get("rfam_family")
    word = NCRNA_PRODUCT_WORD.get(ftype)
    if family and word:
        fam_words, word_words = norm_words(family), norm_words(word)
        # A family that the class word already covers ('Vault' for a vault_RNA,
        # 'Y_RNA' for a Y_RNA) adds nothing, and on its own is an identifier
        # rather than a product name, so the class word stands alone
        if fam_words and re.search(rf"\b{re.escape(fam_words)}\b", word_words):
            return word, None
        # A family that already carries the class word ('CPEB3_ribozyme') is
        # a product name as it stands
        if re.search(rf"\b{re.escape(word_words)}\b", fam_words):
            return family, None
        return f"{word} {family}", None
    return None, None


def annotate_gff(in_path, out_path, tx_annot, gene_annot, tx_type,
                 submission, args):
    """Stream the release GFF3 and write it back with the annotation added."""
    counts = Counter()
    with smart_open(in_path) as fh, open(out_path, "w") as out:
        for line in fh:
            if line.startswith("#") or not line.strip():
                out.write(line)
                continue
            f = line.rstrip("\n").split("\t")
            if len(f) < 9:
                out.write(line)
                continue
            ftype, attrs = f[2], parse_attrs(f[8])
            fid, parent = attrs.get("ID"), attrs.get("Parent")

            if ftype == "gene" and fid in gene_annot:
                rec = gene_annot[fid]
                if rec["symbol"]:
                    # Both spellings: 'Name' is the GFF3 convention, 'gene' is
                    # what NCBI's table2asn reads the symbol from
                    attrs["Name"] = rec["symbol"]
                    attrs["gene"] = rec["symbol"]
                    counts["gene_symbol"] += 1
                if rec["product"] and rec["product"] != NO_NAME and not submission:
                    attrs["description"] = rec["product"]

            elif fid in tx_annot:
                rec = tx_annot[fid]
                if rec["product"]:
                    attrs["product"] = rec["product"]
                    counts["tx_product"] += 1
                if rec["ec"]:
                    # An EC number on a protein we could not name is a
                    # contradiction, and NCBI's validator says so. The number
                    # stays in the evidence table either way.
                    if rec["product"] == NO_NAME:
                        counts["ec_dropped_no_product"] += 1
                    else:
                        attrs["ec_number"] = rec["ec"]
                xrefs = filter_xrefs(rec["xrefs"], submission)
                if xrefs:
                    attrs["Dbxref"] = xrefs
                if not submission:
                    if rec["go"]:
                        attrs["Ontology_term"] = rec["go"]
                        counts["tx_go"] += 1
                    # Only where the symbol survived: a gene that lost its
                    # symbol to a collision would otherwise still advertise
                    # where the symbol it does not have came from. The dropped
                    # candidate is still in the evidence table.
                    if rec["symbol_source"] and rec.get("gene_symbol"):
                        attrs["symbol_source"] = rec["symbol_source"]
                    if rec["product_source"] not in ("", "none"):
                        attrs["product_source"] = rec["product_source"]

            elif ftype == "CDS" and parent in tx_annot:
                rec = tx_annot[parent]
                if rec["product"]:
                    attrs["product"] = rec["product"]
                # /EC_number is a CDS qualifier in a GenBank record. The copy
                # on the mRNA is what a GFF3 reader expects, but table2asn
                # builds the CDS feature from these lines, so a number that
                # sits only on the mRNA never reaches the submission.
                if rec["ec"] and rec["product"] != NO_NAME:
                    attrs["ec_number"] = rec["ec"]
                    counts["cds_ec_number"] += 1
                xrefs = filter_xrefs(rec["xrefs"], submission)
                if xrefs:
                    attrs["Dbxref"] = xrefs

            elif args.ncrna_products and fid in tx_type and fid not in tx_annot:
                product, note = ncrna_product(ftype, attrs)
                if product:
                    attrs["product"] = product
                    counts["ncrna_product"] += 1
                if note and not attrs.get("note"):
                    attrs["note"] = note
                    counts["ncrna_note"] += 1

            if submission:
                attrs = {k: v for k, v in attrs.items() if k in SUBMISSION_ATTRS}
            f[8] = fmt_attrs(attrs)
            out.write("\t".join(f) + "\n")
    return counts


def write_tx_tsv(path, tx_annot, donors):
    """The evidence table: every source's raw contribution, and what was kept."""
    core = ["transcript", "gene", "gene_symbol", "product", "product_source",
            "symbol_candidate", "symbol_source", "n_go", "go", "ec", "pfam",
            "interpro", "kegg_ko", "kegg_pathway", "cog_category",
            "eggnog_ogs", "eggnog_seed_ortholog", "eggnog_preferred_name",
            "eggnog_pfams", "n_ips_match", "antifam"]
    per_donor = []
    for donor in donors:
        per_donor += [f"{donor.label}_{s}" for s in
                      ("subject", "tier", "pident", "qcov", "scov", "bitscore",
                       "symbol", "product")]
    with open(path, "w") as out:
        out.write("\t".join(core + per_donor) + "\n")
        for tx in sorted(tx_annot):
            rec = tx_annot[tx]
            row = [tx, rec["gene"], rec.get("gene_symbol", ""), rec["product"],
                   rec["product_source"], rec["symbol"], rec["symbol_source"],
                   str(len(rec["go"])), ",".join(rec["go"]), ",".join(rec["ec"]),
                   ",".join(rec["pfam"]), ",".join(sorted(rec["ipr"])),
                   rec["kegg_ko"], rec["kegg_pathway"], rec["cog"],
                   rec["eggnog_ogs"], rec["eggnog_seed"], rec["eggnog_name"],
                   ",".join(rec["pfam_eggnog"]),
                   str(rec["n_ips_match"]), ",".join(rec["antifam"])]
            for donor in donors:
                ev = rec["donors"].get(donor.label)
                if ev is None:
                    row += [""] * 8
                else:
                    row += [ev["subject"], ev["tier"], f"{ev['pident']:.1f}",
                            f"{ev['qcov']:.1f}", f"{ev['scov']:.1f}",
                            f"{ev['bitscore']:.1f}", ev["symbol"], ev["product"]]
            out.write("\t".join(row) + "\n")


def write_gene_tsv(path, gene_annot):
    cols = ["gene", "gene_biotype", "n_transcripts", "symbol", "symbol_source",
            "symbol_status", "symbol_collision_with", "product",
            "product_source", "n_go", "antifam"]
    with open(path, "w") as out:
        out.write("\t".join(cols) + "\n")
        for gene in sorted(gene_annot):
            rec = gene_annot[gene]
            out.write("\t".join([
                gene, rec["biotype"], str(rec["n_tx"]), rec["symbol"],
                rec["symbol_source"], rec["symbol_status"],
                rec["symbol_collision_with"], rec["product"],
                rec["product_source"], str(rec["n_go"]),
                ",".join(rec["antifam"])]) + "\n")


def write_report(path, tx_annot, gene_annot, donors, stats, egg_stats,
                 egg_dropped_go, gff_counts, sub_counts, args):
    lines = []
    add = lines.append
    n_gene = len(gene_annot)
    n_tx = len(tx_annot)

    add("FUNCTIONAL ANNOTATION REPORT")
    add("=" * 78)
    add(f"Protein-coding genes:                    {n_gene:>8}")
    add(f"Their transcripts:                       {n_tx:>8}")
    add("")

    add("GENE SYMBOLS")
    add("-" * 78)
    n_sym = sum(1 for r in gene_annot.values() if r["symbol"])
    pct = 100.0 * n_sym / n_gene if n_gene else 0.0
    add(f"Genes with a symbol:                     {n_sym:>8} ({pct:.1f}%)")
    by_source = Counter(r["symbol_source"] for r in gene_annot.values()
                        if r["symbol"])
    for source, count in by_source.most_common():
        add(f"  from {source:<32} {count:>8}")
    add(f"Symbols claimed by more than one gene:   {stats['symbol_collisions']:>8}")
    add(f"  ... genes that lost their symbol:      {stats['symbols_dropped_collision']:>8}")
    add(f"Thresholds: RBH tier only, identity >= {args.symbol_min_pident}%, "
        f"coverage >= {args.symbol_min_cov}% of both proteins")
    add(f"Donors allowed to donate a symbol, in order: {', '.join(args.symbol_donors_list)}")
    if not args.eggnog_symbols:
        n_egg_only = sum(1 for r in tx_annot.values()
                         if r["eggnog_name"] and not r["symbol"])
        add(f"Transcripts where only eggNOG offered a name (not used, see "
            f"--eggnog_symbols): {n_egg_only}")
    add("")

    add("PRODUCT NAMES")
    add("-" * 78)
    named = [r for r in gene_annot.values() if r["product"] != NO_NAME]
    pct = 100.0 * len(named) / n_gene if n_gene else 0.0
    add(f"Genes with a product name:               {len(named):>8} ({pct:.1f}%)")
    add(f"Genes left as '{NO_NAME}':      {n_gene - len(named):>8}")
    by_source = Counter(r["product_source"].split(":")[0] for r in named)
    for source, count in by_source.most_common():
        add(f"  from {source:<32} {count:>8}")
    by_tier = Counter(r["product_source"] for r in named)
    add(f"  by exact source ({len(by_tier)} in all):")
    shown = by_tier.most_common(12)
    for source, count in shown:
        add(f"    {source:<34} {count:>8}")
    if len(by_tier) > len(shown):
        rest = sum(by_tier.values()) - sum(c for _, c in shown)
        add(f"    {f'... and {len(by_tier) - len(shown)} more sources':<34} {rest:>8}")
    long_names = [(g, r["product"]) for g, r in gene_annot.items()
                  if len(r["product"]) > 120]
    add(f"Product names longer than 120 characters: {len(long_names):>8}"
        "  (NCBI's name checks flag these)")
    for gene, product in sorted(long_names)[:5]:
        add(f"    {gene}  {product[:100]}...")
    add("")

    add("GO TERMS, DOMAINS AND CROSS-REFERENCES")
    add("-" * 78)
    n_go = sum(1 for r in tx_annot.values() if r["go"])
    n_ipr = sum(1 for r in tx_annot.values() if r["ipr"])
    n_pfam = sum(1 for r in tx_annot.values() if r["pfam"])
    n_pfam_egg_only = sum(1 for r in tx_annot.values()
                          if r["pfam_eggnog"] and not r["pfam"])
    n_ec = sum(1 for r in tx_annot.values() if r["ec"])
    n_kegg = sum(1 for r in tx_annot.values() if r["kegg_ko"])
    all_go = {g for r in tx_annot.values() for g in r["go"]}
    for label, count in (("with >= 1 GO term", n_go),
                         ("with >= 1 InterPro entry", n_ipr),
                         ("with >= 1 PFAM domain", n_pfam),
                         ("with an EC number", n_ec),
                         ("with a KEGG KO", n_kegg)):
        pct = 100.0 * count / n_tx if n_tx else 0.0
        add(f"Transcripts {label:<28} {count:>8} ({pct:.1f}%)")
    add(f"Distinct GO terms used:                  {len(all_go):>8}")
    add("The PFAM count is InterProScan accessions aligned to our own protein.")
    add("eggNOG names the models held by the orthologous group and appends the")
    add("seed ortholog's coordinates, which are not ours, so those are kept in")
    add(f"the evidence table only: {n_pfam_egg_only} transcripts have such a name "
        "and no accession.")
    add("")

    add("DONOR CONTRIBUTIONS")
    add("-" * 78)
    for donor in donors:
        tiers = Counter(r["donors"][donor.label]["tier"] for r in tx_annot.values()
                        if donor.label in r["donors"])
        total = sum(tiers.values())
        pct = 100.0 * total / n_tx if n_tx else 0.0
        add(f"{donor.label:<16} {total:>8} transcripts with a hit ({pct:.1f}%)")
        for tier, count in tiers.most_common():
            add(f"    {tier:<28} {count:>8}")
    add("")

    if egg_stats:
        add("EGGNOG CONFIDENCE FILTER")
        add("-" * 78)
        add(f"Queries in the annotations file:         {egg_stats['queries']:>8}")
        for key in sorted(k for k in egg_stats if k.startswith("dropped_")):
            add(f"  {key:<38} {egg_stats[key]:>8}")
        add(f"(threshold: --eggnog_min_conf {args.eggnog_min_conf}; "
            "'-' means the tool recorded no confidence and the value was kept)")
        # The GO drop is by far the largest, and reporting only how often the
        # filter fired says nothing about what it cost. This does.
        would_gain = sum(1 for tx, r in tx_annot.items()
                         if egg_dropped_go.get(tx) and not r["go"])
        unused = set()
        for tx, dropped in egg_dropped_go.items():
            if tx in tx_annot:
                unused |= dropped - all_go
        if would_gain or unused:
            add(f"Cost of that threshold, for GO: {would_gain} transcripts that "
                f"now have no GO term at all")
            add(f"would gain one, and {len(unused)} GO terms not now used would "
                "enter. Loosen with")
            add("--eggnog_min_conf l if that trade is worth making.")
        add("")

    add("SPURIOUS-MODEL FLAGS (AntiFam)")
    add("-" * 78)
    flagged = sorted((g, r["antifam"]) for g, r in gene_annot.items()
                     if r["antifam"])
    add(f"Genes with an AntiFam hit:               {len(flagged):>8}")
    add("An AntiFam hit means the model matches a family of things that are not")
    add("proteins. These are candidates for removal, not for annotation.")
    for gene, hits in flagged[:40]:
        add(f"    {gene}  {','.join(hits)}")
    if len(flagged) > 40:
        add(f"    ... and {len(flagged) - 40} more (see the gene table)")
    add("")

    if gff_counts or sub_counts:
        add("WRITTEN TO THE GFF3")
        add("-" * 78)
        add(f"  {'':<38} {'full':>8} {'submission':>11}")
        for key in sorted(set(gff_counts) | set(sub_counts)):
            add(f"  {key:<38} {gff_counts[key]:>8} {sub_counts[key]:>11}")
        add("The submission-safe GFF3 keeps only the attributes INSDC accepts,")
        add("so GO terms and our own provenance fields are in the full one only.")
        add("")

    with open(path, "w") as out:
        out.write("\n".join(lines) + "\n")
    return lines


# ==============================================================================
#                                    MAIN
# ==============================================================================
def parse_args():
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)

    grp = parser.add_argument_group("what is being annotated (pick one)")
    grp.add_argument("--gff", metavar="FILE",
                     help="Release GFF3, e.g. results/release/Gspecies_v1.0.gff3")
    grp.add_argument("--protein_list", metavar="FILE",
                     help="'protein<TAB>gene' per line, for annotating a "
                          "proteome that has no GFF3 here (validation mode)")

    grp = parser.add_argument_group("evidence")
    grp.add_argument("--rbh", action="append", nargs="+", default=[],
                     metavar=("LABEL RBH_TSV", "ANNOT_TSV"),
                     help="A donor, repeatable, in command-line order of "
                          "preference: a label, the rbh.py table, and "
                          "optionally an annotation table from "
                          "refseq-annot-table.awk. Without the third argument "
                          "the names are parsed out of the Swiss-Prot FASTA "
                          "title in the 'stitle' column")
    grp.add_argument("--eggnog", metavar="FILE",
                     help="emapper '.emapper.annotations' file")
    grp.add_argument("--ips", metavar="FILE",
                     help="InterProScan TSV (concatenated over chunks)")

    grp = parser.add_argument_group("how the evidence is used")
    grp.add_argument("--symbol_donors", default="",
                     help="Comma-separated donor labels allowed to donate a "
                          "gene symbol, in order of preference [default: the "
                          "donors that have an annotation table, i.e. the "
                          "RefSeq ones - Swiss-Prot symbols are dominated by "
                          "mammalian nomenclature]")
    grp.add_argument("--placeholder_symbol", action="append", default=[],
                     metavar="REGEX",
                     help="Regex for symbols that are placeholders, in addition "
                          "to the built-in ones (e.g. '^C[GR]\\d+$' for FlyBase "
                          "CG/CR IDs). Repeatable")
    grp.add_argument("--symbol_min_pident", type=float, default=50.0,
                     help="Minimum %% identity for a symbol [default: 50]")
    grp.add_argument("--symbol_min_cov", type=float, default=70.0,
                     help="Minimum %% coverage of BOTH proteins for a symbol "
                          "[default: 70]")
    grp.add_argument("--product_tiers", default="RBH,forward_best",
                     help="Hit tiers a product name may come from "
                          "[default: RBH,forward_best]")
    grp.add_argument("--eggnog_min_conf", choices=("h", "m", "l"), default="m",
                     help="Lowest eggNOG per-field confidence to keep "
                          "[default: m]")
    grp.add_argument("--eggnog_symbols", action="store_true",
                     help="Also allow eggNOG 'Preferred_name' as a symbol "
                          "[default: record it in the table but do not use it]")
    grp.add_argument("--eggnog_products", action="store_true",
                     help="Also allow the eggNOG 'Description' as a product "
                          "name. Only does anything for output from "
                          "eggNOG-mapper 2.1.x, which still had that column")
    grp.add_argument("--no_domain_products", action="store_true",
                     help="Do not fall back on '<X> domain-containing protein' "
                          "names from InterProScan")
    grp.add_argument("--no_ncrna_products", dest="ncrna_products",
                     action="store_false",
                     help="Do not add /product to tRNA and ncRNA features "
                          "[default: add them, INSDC requires them]")

    grp = parser.add_argument_group("output")
    grp.add_argument("--out_tsv", metavar="FILE",
                     help="Per-transcript evidence table")
    grp.add_argument("--out_gene_tsv", metavar="FILE",
                     help="Per-gene summary table")
    grp.add_argument("--out_gff", metavar="FILE",
                     help="The input GFF3 with the annotation added "
                          "(requires --gff)")
    grp.add_argument("--out_gff_submission", metavar="FILE",
                     help="Same, reduced to the attributes and databases INSDC "
                          "accepts (requires --gff)")
    grp.add_argument("--out_report", metavar="FILE", help="Text report")
    grp.add_argument("--print_submission_attrs", action="store_true",
                     help="Print the GFF3 attributes the submission-safe file "
                          "keeps, one line, and exit. The wrapper script uses "
                          "this to check the output rather than keeping its "
                          "own copy of the list")

    args = parser.parse_args()

    if args.print_submission_attrs:
        return args
    if bool(args.gff) == bool(args.protein_list):
        parser.error("give exactly one of --gff and --protein_list")
    if (args.out_gff or args.out_gff_submission) and not args.gff:
        parser.error("--out_gff/--out_gff_submission need --gff")
    if not args.out_tsv:
        parser.error("--out_tsv is required")
    if not args.rbh:
        parser.error("at least one --rbh donor is required")
    for tier in args.product_tiers.split(","):
        if tier not in ("RBH", "forward_best"):
            parser.error(f"unknown tier '{tier}' in --product_tiers")
    return args


def main():
    args = parse_args()
    if args.print_submission_attrs:
        print(" ".join(SUBMISSION_ATTRS))
        return
    PLACEHOLDER_SYMBOL.extend(re.compile(p) for p in args.placeholder_symbol)

    # ---- the donors, in the order they were given
    donors, labels = [], []
    for spec in args.rbh:
        if not 2 <= len(spec) <= 3:
            sys.exit("ERROR: --rbh takes 'LABEL RBH_TSV [ANNOT_TSV]', got: "
                     + " ".join(spec))
        label, rbh_path = spec[0], spec[1]
        if label in labels:
            sys.exit(f"ERROR: donor label '{label}' given twice")
        labels.append(label)
        donors.append(Donor(label, rbh_path, spec[2] if len(spec) == 3 else None))
    for donor in donors:
        donor.load()
        print(f"Donor {donor.label}: {len(donor.hits)} proteins with a hit"
              + (f", {len(donor.annot)} donor annotations"
                 if donor.annot_path else ", names from the Swiss-Prot title"))

    if args.symbol_donors:
        args.symbol_donors_list = [s for s in args.symbol_donors.split(",") if s]
        unknown = [s for s in args.symbol_donors_list if s not in labels]
        if unknown:
            sys.exit(f"ERROR: --symbol_donors names donors that were not given "
                     f"with --rbh: {','.join(unknown)}")
    else:
        args.symbol_donors_list = [d.label for d in donors if d.annot_path]
        if not args.symbol_donors_list:
            print("WARNING: no donor has an annotation table, so no gene "
                  "symbols will be assigned (see --symbol_donors)")

    # ---- the other evidence
    eggnog, egg_stats, egg_dropped_go = {}, None, {}
    if args.eggnog:
        eggnog, egg_stats, egg_dropped_go = read_eggnog(args.eggnog,
                                                        args.eggnog_min_conf)
        print(f"eggNOG: {len(eggnog)} queries")
    ips = {}
    if args.ips:
        ips = read_ips(args.ips)
        print(f"InterProScan: {len(ips)} proteins with >= 1 match")

    # ---- what we are annotating
    if args.gff:
        tx2gene, gene_biotype, tx_type, gene_txs = read_gff_relations(args.gff)
    else:
        tx2gene, gene_biotype, tx_type, gene_txs = read_protein_list(args.protein_list)
    n_coding = sum(1 for b in gene_biotype.values() if b == CODING_BIOTYPE)
    print(f"Input: {len(gene_biotype)} genes ({n_coding} {CODING_BIOTYPE}), "
          f"{len(tx2gene)} transcripts")
    if n_coding == 0:
        sys.exit(f"ERROR: no genes with gene_biotype={CODING_BIOTYPE}")

    # ---- the classic silent failure is IDs that do not match between files
    ours = set(tx2gene)
    for label, keys in ([(d.label, set(d.hits)) for d in donors]
                        + ([("eggnog", set(eggnog))] if eggnog else [])
                        + ([("interproscan", set(ips))] if ips else [])):
        shared = len(ours & keys)
        pct = 100.0 * shared / len(keys) if keys else 0.0
        print(f"  IDs shared with {label:<16} {shared:>8} "
              f"({pct:.1f}% of that file)")
        if keys and shared == 0:
            sys.exit(f"ERROR: not one ID from {label} matches a transcript in "
                     "the input - the wrong file, or a different ID style")

    # ---- decide
    tx_annot, gene_annot, stats = decide(tx2gene, gene_biotype, tx_type,
                                         gene_txs, donors,
                                         args.symbol_donors_list, eggnog, ips,
                                         args)

    # ---- write
    write_tx_tsv(args.out_tsv, tx_annot, donors)
    print(f"Wrote {len(tx_annot)} transcripts to {args.out_tsv}")
    if args.out_gene_tsv:
        write_gene_tsv(args.out_gene_tsv, gene_annot)
        print(f"Wrote {len(gene_annot)} genes to {args.out_gene_tsv}")
    gff_counts, sub_counts = Counter(), Counter()
    if args.out_gff:
        gff_counts = annotate_gff(args.gff, args.out_gff, tx_annot, gene_annot,
                                  tx_type, False, args)
        print(f"Wrote the annotated GFF3 to {args.out_gff}")
    if args.out_gff_submission:
        sub_counts = annotate_gff(args.gff, args.out_gff_submission, tx_annot,
                                  gene_annot, tx_type, True, args)
        print(f"Wrote the submission-safe GFF3 to {args.out_gff_submission}")

    report = args.out_report or (args.out_tsv + ".report.txt")
    lines = write_report(report, tx_annot, gene_annot, donors, stats, egg_stats,
                         egg_dropped_go, gff_counts, sub_counts, args)
    print()
    print("\n".join(lines))
    print(f"(this report is also in {report})")


if __name__ == "__main__":
    main()
