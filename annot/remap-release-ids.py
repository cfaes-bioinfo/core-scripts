#!/usr/bin/env python3
"""Update release IDs in an evidence table after the release GFF3 is rebuilt.

build-release-gff3.py numbers genes by position, so removing a gene changes
the IDs of all genes after it. Tables keyed on the old IDs (InterProScan,
eggNOG-mapper, DIAMOND/RBH) would then match the wrong genes without an error.

This script maps old ID -> original tool ID (column 2 of both id-map.tsv files)
-> new ID. Rows for genes that are no longer in the release are dropped.
"""

import argparse
import sys


def read_idmap(path):
    """Return {release_id: orig_id} for transcript-level rows."""
    out = {}
    with open(path) as fh:
        header = next(fh)
        if not header.startswith("release_id"):
            sys.exit(f"ERROR: {path} does not start with a 'release_id' header")
        for line in fh:
            release_id, orig_id, feature = line.rstrip("\n").split("\t")
            if feature == "gene":
                continue
            out[release_id] = orig_id
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--old_idmap", required=True, help="id-map.tsv from before the rebuild")
    ap.add_argument("--new_idmap", required=True, help="id-map.tsv from after the rebuild")
    ap.add_argument("-i", "--infile", required=True, help="Table to rewrite")
    ap.add_argument("-o", "--outfile", required=True, help="Rewritten table")
    ap.add_argument("--col", type=int, default=1,
                    help="1-based column holding the release ID (default: 1)")
    ap.add_argument("--sep", default="\t", help="Field separator (default: tab)")
    ap.add_argument("--comment", default="#",
                    help="Lines starting with this are copied through (default: '#')")
    ap.add_argument("--header", action="store_true",
                    help="Copy the first line through untouched (a column header "
                         "that does not start with --comment, as the RBH tables have)")
    args = ap.parse_args()

    old = read_idmap(args.old_idmap)
    new = read_idmap(args.new_idmap)
    by_orig = {orig: rel for rel, orig in new.items()}
    if len(by_orig) != len(new):
        sys.exit(f"ERROR: orig_id is not unique in {args.new_idmap}")

    # old release ID -> new release ID; absent means the gene is no longer there
    remap = {rel: by_orig[orig] for rel, orig in old.items() if orig in by_orig}
    gone = len(old) - len(remap)
    print(f"{len(old)} old / {len(new)} new transcript IDs; "
          f"{len(remap)} map across, {gone} dropped with their gene")

    col = args.col - 1
    n_in = n_mapped = n_dropped = n_unknown = 0
    seen_header = False
    unknown_examples = []
    with open(args.infile) as fh, open(args.outfile, "w") as out:
        for line in fh:
            if args.header and not seen_header:
                seen_header = True
                out.write(line)
                continue
            if args.comment and line.startswith(args.comment):
                out.write(line)
                continue
            n_in += 1
            fields = line.rstrip("\n").split(args.sep)
            key = fields[col]
            if key in remap:
                fields[col] = remap[key]
                out.write(args.sep.join(fields) + "\n")
                n_mapped += 1
            elif key in old:
                n_dropped += 1                      # its gene left the release
            else:
                n_unknown += 1                      # not a release ID at all
                if len(unknown_examples) < 5:
                    unknown_examples.append(key)

    print(f"{args.infile}: {n_in} rows in, {n_mapped} rewritten, "
          f"{n_dropped} dropped, {n_unknown} unrecognised")
    if n_unknown:
        sys.exit(f"ERROR: {n_unknown} rows hold an ID that is in neither id-map, "
                 f"e.g. {unknown_examples} - is column {args.col} the right one?")
    if n_mapped == 0:
        sys.exit(f"ERROR: not one row of {args.infile} was rewritten")


if __name__ == "__main__":
    main()
