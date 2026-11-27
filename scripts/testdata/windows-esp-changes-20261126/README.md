# Real Windows ESP changes, captured 2026-11-26 (elevated run evidence-20261126T112427)

Every byte that differed between the ESP Snapgeist captured and the same ESP after Windows had the
restored disk attached, for the two published destinations ("fit" and "large"). Columns: offset in
the partition, sector, captured value (hex), value after Windows (hex). 600 bytes each.

Engine read-back had verified the restored bytes before the new layout was published. These changes
are Windows creating a System Volume Information folder (BitLocker service subfolders) in free space,
plus the matching FAT entries and FSInfo counters, within ~50 ms of publication. The two disks differ
only in directory-entry timestamps (fields 13, 14, 22). Used as fixed test data; never regenerated.
