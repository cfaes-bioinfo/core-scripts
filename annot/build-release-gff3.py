#!/usr/bin/env python3
"""Merge the coding, tRNA, rRNA and Rfam ncRNA annotations into one release GFF3.

Only the coding input (from AGAT) has a full gene -> mRNA -> exon/CDS hierarchy:

  coding (AGAT)      gene -> mRNA -> exon + CDS
  tRNA (tRNAscan-SE) tRNA -> exon, no gene parent
  rRNA (barrnap)     rRNA only: no gene parent, no exon, no ID
  ncRNA (cmscan)     one line per hit, with the Rfam family name in column 3,
                     no gene parent, no exon

The tRNA, rRNA and ncRNA features are converted to gene -> RNA -> exon, Rfam
families get an SO type based on their Rfam type, and all features are sorted
and given release IDs.

  - Rfam families whose type does not start with 'Gene' (e.g. 'Cis-reg') are
    not genes. They are written to a separate GFF3 as 'regulatory' or
    'stem_loop' features.
  - All CDS segments of a transcript get the same ID.
  - CDS phases are recomputed from the segment lengths.
  - Original IDs are kept in an 'orig_id' attribute and in an ID map file.
  - Gene models listed in --exclude are removed before IDs are assigned.
  - Only --coding is required: the tRNA, rRNA and Rfam inputs are optional.
"""

import argparse
import bisect
import sys
from collections import Counter

STOP_CODONS = {"TAA", "TAG", "TGA"}
COMPLEMENT = str.maketrans("ACGTNacgtn", "TGCANtgcan")


class Fasta:
    """Random access to a FASTA via its .fai index."""

    def __init__(self, fasta_path, fai_path):
        self.path = fasta_path
        self.index = {}
        with open(fai_path) as fh:
            for line in fh:
                name, length, offset, linebases, linewidth = line.split("\t")[:5]
                self.index[name] = (int(length), int(offset), int(linebases),
                                    int(linewidth))
        self.fh = open(fasta_path, "rb")

    def fetch(self, seqid, start, end):
        """1-based inclusive coordinates."""
        length, offset, linebases, linewidth = self.index[seqid]
        start = max(1, start)
        end = min(length, end)
        if end < start:
            return ""
        begin = offset + (start - 1) // linebases * linewidth + (start - 1) % linebases
        stop = offset + (end - 1) // linebases * linewidth + (end - 1) % linebases
        self.fh.seek(begin)
        return self.fh.read(stop - begin + 1).decode().replace("\n", "").replace("\r", "")


def revcomp(seq):
    return seq.translate(COMPLEMENT)[::-1]


def cds_termini(tx, seqid, fasta):
    """First and last codon of a transcript's CDS, in transcription order.

    A codon can straddle two CDS segments - the shortest here is 3 bp - so the
    bases are gathered by walking the ordered segments rather than taken from
    one of them.
    """
    reverse = tx.strand == "-"
    segs = sorted(tx.cds, key=lambda c: c[0], reverse=reverse)
    first = ""
    for start, end, _phase in segs:
        seq = fasta.fetch(seqid, start, end)
        first += revcomp(seq) if reverse else seq
        if len(first) >= 3:
            break
    last = ""
    for start, end, _phase in reversed(segs):
        seq = fasta.fetch(seqid, start, end)
        last = (revcomp(seq) if reverse else seq) + last
        if len(last) >= 3:
            break
    return first[:3].upper(), last[-3:].upper()


def overlaps_any(intervals, start, end):
    """Do [start, end] (1-based inclusive) hit any interval in a sorted list?"""
    if not intervals:
        return False
    starts = intervals["starts"]
    max_ends = intervals["max_ends"]
    i = bisect.bisect_right(starts, end)
    # walk back while an earlier interval could still reach past 'start'
    while i > 0:
        i -= 1
        if max_ends[i] < start:
            return False
        if intervals["ends"][i] >= start:
            return True
    return False


def build_intervals(spans):
    spans = sorted(spans)
    starts = [s for s, _ in spans]
    ends = [e for _, e in spans]
    max_ends, running = [], 0
    for e in ends:
        running = max(running, e)
        max_ends.append(running)
    return {"starts": starts, "ends": ends, "max_ends": max_ends}

# Rfam sub-type -> (SO term for GFF3 column 3, INSDC ncRNA_class).
# Rfam type strings run general to specific ('Gene; snRNA; snoRNA; CD-box;'),
# so the LAST recognised sub-type wins: that turns the example into snoRNA
# rather than snRNA.
SUBTYPE_SO = {
    "rRNA": ("rRNA", "rRNA"),
    "tRNA": ("tRNA", "tRNA"),
    "miRNA": ("miRNA", "miRNA"),
    "snRNA": ("snRNA", "snRNA"),
    "snoRNA": ("snoRNA", "snoRNA"),
    "scaRNA": ("snoRNA", "scaRNA"),
    "lncRNA": ("lnc_RNA", "lncRNA"),
    "antisense": ("antisense_RNA", "antisense_RNA"),
    "ribozyme": ("ribozyme", "ribozyme"),
    "sRNA": ("ncRNA", "other"),
    "CRISPR": ("ncRNA", "other"),
}

# Families whose Rfam type is the bare 'Gene;' but which have a specific SO term
FAMILY_SO = {
    "Vault": ("vault_RNA", "vault_RNA"),
    "Metazoa_SRP": ("SRP_RNA", "SRP_RNA"),
    "Bacteria_small_SRP": ("SRP_RNA", "SRP_RNA"),
    "Y_RNA": ("Y_RNA", "Y_RNA"),
    "Telomerase-vert": ("telomerase_RNA", "telomerase_RNA"),
    "RNaseP_nuc": ("RNase_P_RNA", "RNase_P_RNA"),
    "RNase_MRP": ("RNase_MRP_RNA", "RNase_MRP_RNA"),
}

FALLBACK_SO = ("ncRNA", "other")

# Cis-regulatory elements are not genes. INSDC gives them the 'regulatory'
# feature key with a mandatory /regulatory_class, or the 'stem_loop' key; the
# tables below map Rfam onto those. Values are (GFF3 column 3, regulatory_class),
# and a class of None means the 'stem_loop' key, which takes no such qualifier.
#
# Rfam Cis-reg sub-type -> INSDC. Driven by Rfam's own type string where it is
# specific enough to decide the class on its own.
CISREG_SUBTYPE = {
    "riboswitch": ("riboswitch", "riboswitch"),
    "frameshift_element": ("recoding_stimulatory_region", "recoding_stimulatory_region"),
    "IRES": ("internal_ribosome_entry_site", "ribosome_binding_site"),
}

# Families whose Rfam type is the bare 'Cis-reg;' but whose identity fixes the
# class. Everything else falls through to the description-based rule below.
CISREG_FAMILY = {
    "SECIS_1": ("recoding_stimulatory_region", "recoding_stimulatory_region"),
    "SECIS_2": ("recoding_stimulatory_region", "recoding_stimulatory_region"),
    "IRE_I": ("regulatory_region", "response_element"),
    "IRE_II": ("regulatory_region", "response_element"),
}

CISREG_FALLBACK = ("regulatory_region", "other")


def cisreg_insdc(family, rfam_type, description):
    """(GFF3 type, /regulatory_class) for a cis-regulatory family."""
    for part in (p.strip() for p in rfam_type.split(";")):
        if part in CISREG_SUBTYPE:
            return CISREG_SUBTYPE[part]
    if family in CISREG_FAMILY:
        return CISREG_FAMILY[family]
    # Rfam's own wording decides the rest: a family it calls a stem-loop gets
    # the INSDC 'stem_loop' key, which is a structure rather than a class
    lowered = description.lower()
    if "stem-loop" in lowered or "stem loop" in lowered:
        return ("stem_loop", None)
    return CISREG_FALLBACK


def escape(value):
    """Escape the characters GFF3 reserves inside an attribute value."""
    out = str(value)
    for char, code in (("%", "%25"), (";", "%3B"), ("=", "%3D"),
                       ("&", "%26"), (",", "%2C"), ("\t", "%09")):
        out = out.replace(char, code)
    return out


def parse_attrs(field):
    attrs = {}
    for part in field.rstrip(";").split(";"):
        part = part.strip()
        if not part or "=" not in part:
            continue
        key, _, value = part.partition("=")
        attrs[key] = value
    return attrs


def fmt_attrs(pairs):
    """Format (key, value) pairs. A list value becomes a GFF3 multi-value:
    each element is escaped and they are joined with the reserved comma."""
    out = []
    for key, value in pairs:
        if value in (None, "") or value == []:
            continue
        if isinstance(value, (list, tuple)):
            out.append(f"{key}=" + ",".join(escape(v) for v in value))
        else:
            out.append(f"{key}={escape(value)}")
    return ";".join(out)


class Transcript:
    def __init__(self, ftype, start, end, strand, score, source, orig_id, extra):
        self.ftype = ftype
        self.start = start
        self.end = end
        self.strand = strand
        self.score = score
        self.source = source
        self.orig_id = orig_id
        self.extra = extra          # list of (key, value) carried through
        self.tags = []              # GENCODE-style quality tags, one attribute
        self.exons = []             # [(start, end)]
        self.cds = []               # [(start, end, phase)]


class Gene:
    def __init__(self, seqid, source, start, end, strand, biotype, orig_id):
        self.seqid = seqid
        self.source = source
        self.start = start
        self.end = end
        self.strand = strand
        self.biotype = biotype
        self.orig_id = orig_id
        self.txs = []


def read_gff(path):
    """Yield parsed data lines; skip pragmas, comments and short lines."""
    with open(path) as fh:
        for line in fh:
            if line.startswith("#"):
                continue
            fields = line.rstrip("\n").rstrip("\r").split("\t")
            if len(fields) < 9:
                continue
            fields[3] = int(fields[3])
            fields[4] = int(fields[4])
            yield fields


def parse_coding(path):
    """The coding GFF3 already has the hierarchy; carry it over as-is."""
    genes, by_id, tx_by_id = {}, {}, {}
    order = []
    for seqid, source, ftype, start, end, score, strand, phase, attr in read_gff(path):
        attrs = parse_attrs(attr)
        if ftype == "gene":
            gid = attrs["ID"]
            gene = Gene(seqid, source, start, end, strand, "protein_coding", gid)
            by_id[gid] = gene
            order.append(gene)
        elif ftype in ("mRNA", "transcript"):
            tx = Transcript("mRNA", start, end, strand, score, source, attrs["ID"], [])
            tx_by_id[attrs["ID"]] = tx
            by_id[attrs["Parent"]].txs.append(tx)
        elif ftype == "exon":
            tx_by_id[attrs["Parent"]].exons.append((start, end))
        elif ftype == "CDS":
            tx_by_id[attrs["Parent"]].cds.append((start, end, phase))
    genes.clear()
    return order


def parse_trnascan(path):
    """tRNA -> exon, missing only the gene level."""
    by_id, order = {}, []
    for seqid, source, ftype, start, end, score, strand, phase, attr in read_gff(path):
        attrs = parse_attrs(attr)
        if ftype == "tRNA":
            extra = [(k, attrs[k]) for k in ("isotype", "anticodon") if k in attrs]
            gene = Gene(seqid, source, start, end, strand, "tRNA", attrs["ID"])
            tx = Transcript("tRNA", start, end, strand, score, source, attrs["ID"], extra)
            gene.txs.append(tx)
            by_id[attrs["ID"]] = tx
            order.append(gene)
        elif ftype == "exon":
            by_id[attrs["Parent"]].exons.append((start, end))
    return order


def parse_barrnap(path, id_stem="rrna"):
    """rRNA lines only: no gene, no exon and no ID, so all three are made here."""
    order = []
    for n, (seqid, source, ftype, start, end, score,
            strand, phase, attr) in enumerate(read_gff(path), start=1):
        if ftype != "rRNA":
            continue
        attrs = parse_attrs(attr)
        orig_id = f"{id_stem}_{n:06d}"
        extra = [(k, attrs[k]) for k in ("Name", "product", "note") if k in attrs]
        gene = Gene(seqid, source, start, end, strand, "rRNA", orig_id)
        tx = Transcript("rRNA", start, end, strand, score, source, orig_id, extra)
        tx.exons.append((start, end))
        gene.txs.append(tx)
        order.append(gene)
    return order


def read_rfam_types(path):
    """family -> (type, description). Older tables have no description column."""
    types = {}
    with open(path) as fh:
        for line in fh:
            if line.startswith("#"):
                continue
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 3:
                types[parts[1]] = (parts[2], parts[3] if len(parts) > 3 else "")
    return types


def rfam_so_term(family, rfam_type):
    """(SO term, ncRNA class) for a family, or None when it is not an ncRNA gene."""
    if family in FAMILY_SO:
        return FAMILY_SO[family]
    parts = [p.strip() for p in rfam_type.split(";") if p.strip()]
    if not parts or parts[0] != "Gene":
        return None
    hit = None
    for part in parts[1:]:
        if part in SUBTYPE_SO:
            hit = SUBTYPE_SO[part]
    return hit if hit else FALLBACK_SO


def parse_rfam(path, types, id_stem="ncrna"):
    """Flat cmscan hits: type them from Rfam, and split off the non-genes."""
    order, cis_reg, unknown = [], [], Counter()
    for seqid, source, ftype, start, end, score, strand, phase, attr in read_gff(path):
        attrs = parse_attrs(attr)
        family = attrs.get("rfam_family", ftype)
        if family not in types:
            unknown[family] += 1
        rfam_type, description = types.get(family, ("", ""))
        so = rfam_so_term(family, rfam_type)
        if so is None:
            cis_reg.append({
                "seqid": seqid, "source": source, "family": family,
                "start": start, "end": end, "score": score, "strand": strand,
                "rfam_type": rfam_type, "description": description,
                "orig_id": attrs.get("ID", ""), "evalue": attrs.get("evalue", ""),
            })
            continue
        so_term, ncrna_class = so
        orig_id = attrs.get("ID", f"{id_stem}_{len(order) + 1:06d}")
        extra = [("rfam_family", family), ("ncrna_class", ncrna_class)]
        if "evalue" in attrs:
            extra.append(("evalue", attrs["evalue"]))
        gene = Gene(seqid, source, start, end, strand, so_term, orig_id)
        tx = Transcript(so_term, start, end, strand, score, source, orig_id, extra)
        tx.exons.append((start, end))
        gene.txs.append(tx)
        order.append(gene)
    return order, cis_reg, unknown


def read_exclude(path):
    """Read gene IDs to drop, one per line; '#' starts a comment."""
    ids = set()
    with open(path) as fh:
        for line in fh:
            line = line.split("#", 1)[0].strip()
            if line:
                ids.add(line.split()[0])
    return ids


def read_fai(path):
    order, lengths = {}, {}
    with open(path) as fh:
        for n, line in enumerate(fh):
            parts = line.split("\t")
            order[parts[0]] = n
            lengths[parts[0]] = int(parts[1])
    return order, lengths


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--coding", required=True, help="Coding GFF3 (gene/mRNA/exon/CDS)")
    ap.add_argument("--trna", help="High-confidence tRNAscan-SE GFF3")
    ap.add_argument("--rrna", help="barrnap GFF3")
    ap.add_argument("--rfam", help="Filtered cmscan/Rfam GFF3")
    ap.add_argument("--rfam_types",
                    help="Family type table from download/dl-rfam-types.sh "
                         "(required with --rfam)")
    ap.add_argument("--fai", required=True,
                    help="Genome .fai, for sequence order and ##sequence-region")
    ap.add_argument("--genome",
                    help="Genome FASTA. Needed to flag transcripts whose CDS has "
                         "no start or stop codon (default: --fai without '.fai')")
    ap.add_argument("--keep_ncrna_in_cds", action="store_true",
                    help="Keep Rfam ncRNA genes that overlap a protein-coding "
                         "exon. Ensembl drops these, which is the default here")
    ap.add_argument("--exclude",
                    help="File of gene IDs to drop from the release, one per "
                         "line ('#' starts a comment). These are the tool's own "
                         "IDs as they appear in the input GFF3s - the ones that "
                         "end up in 'orig_id' - because release IDs do not exist "
                         "yet at this point")
    ap.add_argument("--out_gff", required=True, help="Release GFF3 to write")
    ap.add_argument("--out_cisreg", required=True,
                    help="GFF3 for the Rfam cis-regulatory hits held out of the release")
    ap.add_argument("--out_idmap", required=True, help="new-ID / original-ID table")
    ap.add_argument("--id_prefix", required=True, help="Prefix for release IDs")
    ap.add_argument("--id_step", type=int, default=10,
                    help="Gap between consecutive gene numbers, so genes can be "
                         "inserted later without renumbering (default: 10)")
    args = ap.parse_args()
    if args.rfam and not args.rfam_types:
        ap.error("--rfam needs --rfam_types")

    seq_order, seq_len = read_fai(args.fai)

    coding = parse_coding(args.coding)
    trna = parse_trnascan(args.trna) if args.trna else []
    rrna = parse_barrnap(args.rrna) if args.rrna else []
    rfam, cis_reg, unknown = [], [], Counter()
    if args.rfam:
        types = read_rfam_types(args.rfam_types)
        rfam, cis_reg, unknown = parse_rfam(args.rfam, types)

    if unknown:
        print(f"WARNING: {sum(unknown.values())} hits in {len(unknown)} families are "
              f"absent from {args.rfam_types}; they fall back to a generic ncRNA type",
              file=sys.stderr)
        for fam, n in unknown.most_common(10):
            print(f"    {fam}\t{n}", file=sys.stderr)

    # Drop excluded gene models before anything else looks at them, so a model
    # that is not going into the release cannot influence what else does.
    excluded = read_exclude(args.exclude) if args.exclude else set()
    if excluded:
        present = {g.orig_id for g in coding + trna + rrna + rfam}
        unmatched = sorted(excluded - present)
        if unmatched:
            sys.exit(f"ERROR: {len(unmatched)} ID(s) in {args.exclude} match no "
                     f"gene in any input GFF3: {unmatched[:5]} - a typo, or a "
                     f"list left over from an earlier gene set?")
        coding = [g for g in coding if g.orig_id not in excluded]
        trna = [g for g in trna if g.orig_id not in excluded]
        rrna = [g for g in rrna if g.orig_id not in excluded]
        rfam = [g for g in rfam if g.orig_id not in excluded]

    # Rfam hits inside a protein-coding exon are almost always the coding exon's
    # own structure being matched, not an ncRNA gene sitting inside a CDS.
    # Ensembl drops them; so do we unless asked not to.
    dropped_in_cds = []
    if not args.keep_ncrna_in_cds:
        coding_exons = {}
        for gene in coding:
            for tx in gene.txs:
                coding_exons.setdefault(gene.seqid, []).extend(tx.exons)
        coding_exons = {k: build_intervals(v) for k, v in coding_exons.items()}
        kept = []
        for gene in rfam:
            if overlaps_any(coding_exons.get(gene.seqid), gene.start, gene.end):
                dropped_in_cds.append(gene)
            else:
                kept.append(gene)
        rfam = kept

    genes = coding + trna + rrna + rfam

    missing = sorted({g.seqid for g in genes} - set(seq_order))
    if missing:
        sys.exit(f"ERROR: {len(missing)} sequence IDs are not in {args.fai}, "
                 f"e.g. {missing[:3]} - is this the right genome?")

    # Flag transcripts whose CDS does not begin with a start codon or end with a
    # stop codon. GENCODE/Ensembl call these cds_start_NF / cds_end_NF - "the
    # coding region start/end could not be confirmed". That is the right tag for
    # a prediction whose terminus was not found; NCBI's partial= + start_range=
    # means something else, namely that the feature runs off the end of the
    # sequence, which is not the case here.
    genome_path = args.genome
    if genome_path is None and args.fai.endswith(".fai"):
        genome_path = args.fai[:-4]
    n_start_nf = n_end_nf = 0
    if genome_path:
        fasta = Fasta(genome_path, args.fai)
        for gene in coding:
            for tx in gene.txs:
                if not tx.cds:
                    continue
                first, last = cds_termini(tx, gene.seqid, fasta)
                if first != "ATG":
                    tx.tags.append("cds_start_NF")
                    n_start_nf += 1
                if last not in STOP_CODONS:
                    tx.tags.append("cds_end_NF")
                    n_end_nf += 1

    genes.sort(key=lambda g: (seq_order[g.seqid], g.start, g.end, g.biotype))

    n_exons = n_cds = n_rephased = 0
    width = max(6, len(str(len(genes) * args.id_step)))
    with open(args.out_gff, "w") as out, open(args.out_idmap, "w") as idmap:
        out.write("##gff-version 3\n")
        for seqid in sorted(seq_order, key=lambda s: seq_order[s]):
            out.write(f"##sequence-region {seqid} 1 {seq_len[seqid]}\n")
        idmap.write("release_id\toriginal_id\tfeature\n")

        for i, gene in enumerate(genes, start=1):
            gid = f"{args.id_prefix}_{i * args.id_step:0{width}d}"
            idmap.write(f"{gid}\t{gene.orig_id}\tgene\n")
            attrs = fmt_attrs([("ID", gid), ("gene_biotype", gene.biotype),
                               ("orig_id", gene.orig_id)])
            out.write("\t".join([gene.seqid, gene.source, "gene", str(gene.start),
                                 str(gene.end), ".", gene.strand, ".", attrs]) + "\n")

            for j, tx in enumerate(gene.txs, start=1):
                tid = f"{gid}.{j}"
                idmap.write(f"{tid}\t{tx.orig_id}\t{tx.ftype}\n")
                pairs = [("ID", tid), ("Parent", gid), ("orig_id", tx.orig_id)]
                pairs.extend(tx.extra)
                pairs.append(("tag", tx.tags))
                out.write("\t".join([gene.seqid, tx.source, tx.ftype, str(tx.start),
                                     str(tx.end), tx.score, tx.strand, ".",
                                     fmt_attrs(pairs)]) + "\n")

                # Transcription order, so exon1 is the first exon transcribed
                # and on the minus strand that is the RIGHTMOST one. This is what
                # NCBI RefSeq does; the AGAT input numbers them by coordinate
                # instead. It does not affect coordinate sorting either way: a
                # hierarchical GFF3 is written in gene blocks and is never
                # strictly sorted by start, so bgzip/tabix needs its own sort.
                reverse = tx.strand == "-"
                for k, (start, end) in enumerate(sorted(tx.exons, reverse=reverse), start=1):
                    n_exons += 1
                    out.write("\t".join([gene.seqid, tx.source, "exon", str(start),
                                         str(end), ".", tx.strand, ".",
                                         f"ID={tid}.exon{k};Parent={tid}"]) + "\n")
                # All CDS segments of a transcript share one ID: GFF3 represents a
                # discontinuous feature that way
                # Phases are recomputed from the segment lengths, starting from
                # the first segment's input phase: PASA writes wrong phases for
                # some of the models it updates
                cds_done = 0
                for start, end, phase in sorted(tx.cds, reverse=reverse):
                    if cds_done == 0:
                        first_phase = int(phase) if phase in ("0", "1", "2") else 0
                        cds_done = -first_phase
                    new_phase = str((3 - cds_done % 3) % 3)
                    n_rephased += new_phase != phase
                    phase = new_phase
                    cds_done += end - start + 1
                    n_cds += 1
                    out.write("\t".join([gene.seqid, tx.source, "CDS", str(start),
                                         str(end), ".", tx.strand, phase,
                                         f"ID={tid}.cds;Parent={tid}"]) + "\n")

    # Cis-regulatory elements, typed as INSDC 'regulatory' / 'stem_loop' features
    # rather than left as raw cmscan lines with an Rfam family name in column 3
    cis_reg.sort(key=lambda h: (seq_order.get(h["seqid"], 0), h["start"], h["end"]))
    cisreg_types = Counter()
    with open(args.out_cisreg, "w") as out, open(args.out_idmap, "a") as idmap:
        out.write("##gff-version 3\n")
        out.write("# Rfam hits held OUT of the release annotation: their Rfam type is\n")
        out.write("# not 'Gene', so they are cis-regulatory elements inside mRNAs rather\n")
        out.write("# than ncRNA genes. Ensembl filters these out by biotype and NCBI\n")
        out.write("# RefSeq carries none, so they do not belong in the gene set - but the\n")
        out.write("# hits are real, so they are kept here, typed the way INSDC types such\n")
        out.write("# elements: the 'regulatory' key with a /regulatory_class, or\n")
        out.write("# 'stem_loop', which takes no class. Neither is ever a gene.\n")
        for i, hit in enumerate(cis_reg, start=1):
            ftype, reg_class = cisreg_insdc(hit["family"], hit["rfam_type"],
                                            hit["description"])
            cisreg_types[ftype if reg_class is None else f"{ftype} / {reg_class}"] += 1
            rid = f"{args.id_prefix}_REG_{i * args.id_step:0{6}d}"
            idmap.write(f"{rid}\t{hit['orig_id']}\t{ftype}\n")
            pairs = [("ID", rid), ("orig_id", hit["orig_id"]),
                     ("regulatory_class", reg_class),
                     ("rfam_family", hit["family"]), ("rfam_type", hit["rfam_type"]),
                     ("note", hit["description"]), ("evalue", hit["evalue"])]
            out.write("\t".join([hit["seqid"], hit["source"], ftype, str(hit["start"]),
                                  str(hit["end"]), hit["score"], hit["strand"], ".",
                                  fmt_attrs(pairs)]) + "\n")

    biotypes = Counter(g.biotype for g in genes)
    print(f"Genes written:        {len(genes):>7}")
    print(f"  from coding:        {len(coding):>7}")
    print(f"  from tRNAscan-SE:   {len(trna):>7}")
    print(f"  from barrnap:       {len(rrna):>7}")
    print(f"  from Rfam/cmscan:   {len(rfam):>7}")
    if excluded:
        print(f"Genes dropped via --exclude: {len(excluded):>7}")
    print(f"Transcripts written:  {sum(len(g.txs) for g in genes):>7}")
    print(f"Exons written:        {n_exons:>7}")
    print(f"CDS segments written: {n_cds:>7}")
    print(f"CDS segments with a corrected phase: {n_rephased}")
    if dropped_in_cds:
        print(f"\nRfam ncRNA genes dropped for overlapping a coding exon: "
              f"{len(dropped_in_cds)}")
    print(f"Transcripts tagged cds_start_NF (no start codon):  {n_start_nf}")
    print(f"Transcripts tagged cds_end_NF   (no stop codon):   {n_end_nf}")
    print(f"\nHeld out of the release (Rfam cis-regulatory): {len(cis_reg)}")
    for label, n in cisreg_types.most_common():
        print(f"  {label:<48} {n:>5}")
    print("\nGenes per biotype:")
    for biotype, n in biotypes.most_common():
        print(f"  {biotype:<18} {n:>7}")


if __name__ == "__main__":
    main()
