#! /bin/bash
# Prints the table of contents of a dump of a HAF database (pg_restore -l, given the same arguments), for
# pg_restore -L, without the entries that would fail on restore: the indexes and constraints of the partitions of
# hafd.account_operations and their attachments to the table's indexes. The table and its indexes come with the
# hive_fork_manager extension, so attaching a dumped partition (its TABLE ATTACH entry) already builds an index of
# each of them on the partition and attaches it, which another attached index would conflict with.
set -euo pipefail

pg_restore -l "$@" \
    | grep -vE '^[0-9]+; [0-9]+ [0-9]+ (CONSTRAINT hafd account_operations_p[0-9]+|INDEX hafd [^ ]+_p[0-9]+|INDEX ATTACH hafd [^ ]+_p[0-9]+) '
