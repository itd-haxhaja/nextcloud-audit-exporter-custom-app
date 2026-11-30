#!/usr/bin/env bash
#
# End-to-end test of the Python Nextcloud exporter (audit.nextcloud-exporter)
# against the local test instance.
#
#   MODE=app     — instance has the audit_export app: expect all CSVs
#   MODE=noapp   — vanilla instance: expect only the users/groups/teams CSVs,
#                  the rest must be skipped gracefully (exit code still 0)
#
# Env: MODE (required), NC_URL, NC_USER, NC_PASS, EXPORTER_DIR
# Expected seed data (tests/docker/seed.sh): 10 users + admin, 5 groups +
# admin + auditors, 1 team with 4 members, 52 shares (1 team share, 1 mail
# share), 3 group folders (1 assigned to the team), 1 ACL, 1 external mount.

set -uo pipefail

MODE="${MODE:?set MODE=app or MODE=noapp}"
NC_URL="${NC_URL:-http://localhost:8080}"
NC_USER="${NC_USER:-admin}"
NC_PASS="${NC_PASS:-adminpassword}"

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
EXPORTER_DIR="${EXPORTER_DIR:-$REPO_ROOT/../../nextcloud-exporter/audit.nextcloud-exporter}"
EXPORTER_DIR="$(cd "$EXPORTER_DIR" && pwd)" || { echo "FATAL: exporter repo not found"; exit 1; }

CSV_DIR="$EXPORTER_DIR/csv"
LOG="$(mktemp)"

FAILURES=0

fail() { echo "  FAIL: $*"; FAILURES=$((FAILURES + 1)); }
ok()   { echo "  ok:   $*"; }

# assert_rows <file> <op> <expected>  — data rows (excluding header)
assert_rows() {
    local file="$1" op="$2" expected="$3"
    if [ ! -f "$CSV_DIR/$file" ]; then
        fail "$file missing"
        return
    fi
    local rows=$(( $(wc -l < "$CSV_DIR/$file") - 1 ))
    if [ "$rows" "$op" "$expected" ]; then
        ok "$file has $rows data rows ($op $expected)"
    else
        fail "$file has $rows data rows, expected $op $expected"
    fi
}

assert_absent() {
    if [ -f "$CSV_DIR/$1" ]; then
        fail "$1 exists but must not be produced in $MODE mode"
    else
        ok "$1 not produced (as expected)"
    fi
}

# assert_grep <file> <pattern> <description>  — at least one line matches
assert_grep() {
    if grep -Eq "$2" "$CSV_DIR/$1" 2>/dev/null; then
        ok "$1: $3"
    else
        fail "$1: $3 (no line matches $2)"
    fi
}

# assert_no_grep <file> <pattern> <description>  — no line matches
assert_no_grep() {
    if grep -Eq "$2" "$CSV_DIR/$1" 2>/dev/null; then
        fail "$1: $3 (a line matches $2)"
    else
        ok "$1: $3"
    fi
}

assert_log() {
    if grep -q "$1" "$LOG"; then
        ok "output contains: $1"
    else
        fail "output does not contain: $1"
    fi
}

# ---------------------------------------------------------------------------
# Run the exporter
# ---------------------------------------------------------------------------

echo "==> Running exporter (MODE=$MODE) against $NC_URL"
rm -f "$CSV_DIR"/*.csv

(
    cd "$EXPORTER_DIR" &&
    NEXTCLOUD_BASE_URL="$NC_URL" \
    NEXTCLOUD_USER="$NC_USER" \
    NEXTCLOUD_APP_PASSWORD="$NC_PASS" \
    UPLOAD_TARGETS="" \
    python3 python/main.py
) 2>&1 | tee "$LOG"
EXPORTER_EXIT=${PIPESTATUS[0]}

echo
echo "==> Assertions (MODE=$MODE)"

if [ "$EXPORTER_EXIT" -eq 0 ]; then
    ok "exporter exit code 0"
else
    fail "exporter exited with $EXPORTER_EXIT"
fi

# Users + groups come from the native OCS API — expected in BOTH modes
assert_rows nextcloud_users.csv             -ge 11   # 10 seeded + admin
assert_rows nextcloud_groups.csv            -ge 7    # 5 seeded + admin + auditors
assert_rows nextcloud_group_memberships.csv -ge 22
assert_grep nextcloud_group_memberships.csv '^Gruppen UID,Gruppen Name,User UID,User Anzeigename,Subadmin' "has the user display name column"
assert_grep nextcloud_group_memberships.csv '^group0,group0,user0,Test User 0,True' "user0 with display name, subadmin of group0"

# Teams come from the Teams app's admin API — expected in BOTH modes
assert_rows nextcloud_teams.csv             -eq 1
assert_rows nextcloud_team_memberships.csv  -eq 4    # owner user0 + user1 + group2 + e-mail
assert_grep nextcloud_teams.csv            ',SeedTeam,.*,user0,Test User 0,4,' "SeedTeam with owner and member count"
assert_grep nextcloud_team_memberships.csv ',SeedTeam,user,user0,Test User 0,Owner,' "owner is a user member"
assert_grep nextcloud_team_memberships.csv ',SeedTeam,group,group2,group2,Member,' "group member carries the group id"
assert_grep nextcloud_team_memberships.csv ',SeedTeam,mail,team.guest@example.org,' "e-mail member"
assert_absent nextcloud_activity.csv                     # the activity log is not exported

if [ "$MODE" = "app" ]; then
    assert_rows nextcloud_shares.csv            -eq 52
    assert_grep nextcloud_shares.csv '^Share ID,Share Type Code,Share Type,Owner UID,Owner Anzeigename,Initiator UID,Geteilt mit,Geteilt mit Anzeigename,Pfad,Dateityp,Read,Update,Create,Delete,Reshare,Erstellt,Ablauf' "header without token and bitmask columns"
    assert_grep nextcloud_shares.csv ',7,Circle,user0,Test User 0,user0,[A-Za-z0-9]+,SeedTeam,' "team share resolved to the team name"
    assert_grep nextcloud_shares.csv ',4,Email,user0,Test User 0,user0,mail.recipient@example.org,' "mail share shows the recipient address"
    assert_grep nextcloud_shares.csv ',1,Group,user0,Test User 0,user0,group0,group0,' "group share with owner and group name"
    assert_no_grep nextcloud_shares.csv 'REDACTED' "nothing redacted"
    assert_rows nextcloud_group_folders.csv     -eq 3
    assert_grep nextcloud_group_folders.csv '^[0-9]+,TeamFolder,unlimited,False,SeedTeam,.*""type"": ""team"".*""name"": ""SeedTeam"".*""permissions"": \[""read""' "team folder resolved, permissions by name"
    assert_grep nextcloud_group_folders.csv '^[0-9]+,Projects,1073741824,False,group1,.*""type"": ""group""' "quota in bytes, group assignment"
    assert_rows nextcloud_group_folder_acls.csv -ge 1
    assert_grep nextcloud_group_folder_acls.csv ',group,group2,group2,17,1,read,reshare' "ACL rule resolved: read allowed, reshare denied"
    assert_rows nextcloud_external_storage.csv  -eq 1
    assert_absent nextcloud_ldap_mappings.csv            # user_ldap never enabled
    assert_log "Available modules"
else
    assert_absent nextcloud_shares.csv
    assert_absent nextcloud_group_folders.csv
    assert_absent nextcloud_group_folder_acls.csv
    assert_absent nextcloud_external_storage.csv
    assert_absent nextcloud_ldap_mappings.csv
    assert_log "audit_export app not installed"
    assert_log "partial — users, groups and teams only"
fi

rm -f "$LOG"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "==> exporter e2e ($MODE): PASS"
else
    echo "==> exporter e2e ($MODE): $FAILURES FAILURE(S)"
    exit 1
fi
