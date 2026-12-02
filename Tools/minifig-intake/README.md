# Minifigure photo intake

Turns your own minifigure photos into verified data for the scanner. Each
confirmed photo becomes:

- a **benchmark case**: `ScannerGroundTruthHarnessTests` scores the scanner on it,
  with your photos held out of the index so a photo is never matched to itself;
- an **index entry**: the app's CLIP index gains a real-photo view of that figure,
  so future scans of the same figure match better.

Run everything from the repository root. It runs on this Mac with the app's own
bundled model, so there's nothing to download.

## 1. Drop photos in the inbox

Put `.jpg`, `.jpeg`, `.png` or `.heic` files in `images/figurines/inbox/`.

- One minifigure per photo, roughly centred, whole figure in frame.
- Any background and lighting are fine. Varied is better, since that's what users do.
- Optional: start the filename with the BrickLink id, e.g. `sp002_blacktron.jpg`.
  It is shown as an extra candidate.
- Use unique filenames. A name that's already filed in `images/figurines/` is skipped.

## 2. Prepare the check sheet

```bash
swift Tools/minifig-intake/intake.swift prepare
```

This runs the same offline recognition a device runs (Vision cutout → CLIP) and
opens `images/figurines/inbox/review.html` with the top 5 candidates for each
photo. Add `--brickognize` to also ask the Brickognize cloud API. That uploads
each photo to brickognize.com.

## 3. Check each photo

Click the catalog figure that is exactly what's in the photo. A different variant
of the same character is a different answer. If none match, type the
Rebrickable id (`fig-NNNNNN`, from rebrickable.com). Use **Can't tell** when the
photo is genuinely ambiguous. Press **Save results file** when done; it goes to
`~/Downloads/minifig-labels-….json`.

## 4. Apply

```bash
swift Tools/minifig-intake/intake.swift apply
```

It picks up the newest results file in Downloads; pass a path to use another.
For each photo confirmed with a `fig-` id it:

1. moves the photo to `images/figurines/`
2. records your verdict in `Tools/dinov2-embeddings/real_photos/mapping.json`
   (`owner_review`, including the scanner's first guess)
3. copies it into the benchmark set `real_photos/eval/variants/<fig>/`
4. appends its embedding to `Bricky/Resources/ClipEmbeddings/` as a `real_photo` row

**Can't tell** photos go to `inbox/ambiguous/`. Photos answered with only a
BrickLink id go to `inbox/needs-rebrickable-id/`: look up the `fig-` id, move the
photo back to the inbox and check it again. Unchecked photos stay put.

## 5. Ship and measure

- Rebuild the app to ship the updated index.
- Commit the photos in `images/figurines/`, `mapping.json` and the two
  `ClipEmbeddings` files together.
- Measure with `ScannerGroundTruthHarnessTests`. It writes
  `BrickyTests/GroundTruth/reports/report-*.md`.

`ClipEmbeddingServiceTests.testShippedClipIndexLoadsAndRealPhotoRowsAreLast`
guards the index format.

## Notes

- `Tools/embed_clip_catalog.py` (full index rebuild) reads the same
  `mapping.json`, so verified labels survive a rebuild. Photos with a null
  `figure_id` are skipped.
- The inbox is git-ignored. Only reviewed photos are committed.
