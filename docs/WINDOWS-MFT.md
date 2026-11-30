# The Windows MFT fast path — designed, not built

The one performance item the fork lists as ahead: an administrator's
whole-drive scan on Windows could read the NTFS Master File Table
directly, the way WizTree does, instead of listing folder after folder.
On a large volume that is the difference between minutes and seconds.

**It is not implemented.** Everything the fork ships for Windows is
compile-verified only — no part of it has run on a real Windows
machine — and a scanner that reads raw volume data is the wrong first
thing to write blind. This note is the design, so the work starts from
the constraints instead of from zero.

## The shape

1. **Open the volume raw.** `CreateFileW("\\.\C:")` with
   `GENERIC_READ`, which needs an elevated token; without it, fall back
   to the ordinary listing scan silently.
2. **Ask for the NTFS layout.** `DeviceIoControl(FSCTL_GET_NTFS_VOLUME_DATA)`
   answers the MFT's starting LCN and the size of one record (1 KiB,
   but read it).
3. **Read the MFT in large aligned runs.** Records are identified by
   their `FILE` signature; each carries its own number (which *is* its
   file id, the same id the listing scan stores) and its parent's
   number in the `$FILE_NAME` attribute.
4. **Build the tree from parent references.** Every record knows its
   parent, so one pass over the MFT yields the whole folder tree with
   sizes and write times, with no directory listing at all.
5. **Reconcile with the ordinary scan's semantics.** The MFT has no
   notion of the scanner's rules: hard links (several `$FILE_NAME`
   attributes — split shares the way the listing scan does), reparse
   points (junctions stay out), files the user can't read (the MFT sees
   them all; the listing scan marks them unreadable). The tree the page
   sees must mean the same thing on both paths.

## Why it waits

- No Windows machine has ever run this fork; the removal paths and the
  listing scan need a real session first.
- Step 5 is the whole difficulty, and it is exactly where a silent
  discrepancy would produce a tree that *looks* right — the worst
  failure mode for a tool that deletes.
- The incremental scan (snapshot format 8) makes repeat scans of an
  unchanged disk nearly free on Windows too, which takes most of the
  urgency out of the cold scan.

When it is built, it lands as a platform option behind an explicit
flag, off by default, with the listing scan as the fallback and the
cross-check — the same posture the ring reader should have had.
