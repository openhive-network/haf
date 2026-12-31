#!/usr/bin/env bash

extension_path="$1"
test_path="$2"
setup_scripts_dir_path="$3"
postgres_port="$4"
script_to_execute_after_testfun="$5"

. ./tools/common.sh

if [ -n "${script_to_execute_after_testfun}" ] && [ ! -x "${script_to_execute_after_testfun}" ]; then
  echo "FAILED: the update script generator ${script_to_execute_after_testfun} is missing or not executable, is hive_fork_manager installed?"
  exit 1
fi

# The update holds a lock on each object of the extension until it commits, so several tests updating at once (ctest
# runs them in parallel) can exhaust the server's shared lock table. Updates hold this file shared; one that ran out
# of the lock table runs again holding it exclusively, alone.
update_lock_file=/tmp/hfm_functional_tests_update.lock

update_extension() {
  local log rc
  log=$(mktemp)
  ( flock -s 9 && sudo "${script_to_execute_after_testfun}" --haf-db-name="$DB_NAME" ) 9>>"$update_lock_file" 2>&1 | tee "$log"
  rc=${PIPESTATUS[0]}
  if [ "$rc" -ne 0 ] && grep -q "out of shared memory" "$log"; then
    echo "The update ran out of the shared lock table, updating again alone..."
    ( flock -x 9 && sudo "${script_to_execute_after_testfun}" --haf-db-name="$DB_NAME" ) 9>>"$update_lock_file"
    rc=$?
  fi
  rm -f "$log"
  return "$rc"
}

setup_test_database "$setup_scripts_dir_path" "$postgres_port" "$test_path" "$extension_path"

trap on_exit EXIT;

psql -U haf_admin -p "$postgres_port" -d "$DB_NAME" -a -v ON_ERROR_STOP=on -f  ./tools/test_tools.sql;
evaluate_result $?

psql -U haf_admin -p "$postgres_port" -d "$DB_NAME" -a -v ON_ERROR_STOP=on -f  ./tools/mocks.sql;
evaluate_result $?

users="haf_admin test_hived alice alice_impersonal bob"
tests="given when error then"

for testfun in ${tests}; do
  for user in ${users}; do
    if [ "${testfun}" = "error" ]; then
      body="raise exception 'Expected to fail';"
    else
      body=""
    fi
    query="
CREATE OR REPLACE PROCEDURE ${user}_test_${testfun}()
LANGUAGE plpgsql
AS
\$\$
BEGIN
$body
END
\$\$;"
    psql -U haf_admin -p "$postgres_port" -d "$DB_NAME" -v ON_ERROR_STOP=on -c "$query"
    evaluate_result $?
  done
done

# add test functions:
# load tests function
psql -U haf_admin -p "$postgres_port" -d "$DB_NAME" -a -v ON_ERROR_STOP=on -f  "${test_path}"
evaluate_result $?

# you can use alice_test_given, alice_test_when, alice_test_error, alice_test_then and their bob's and test_hived equivalents

for testfun in ${tests}; do
  for user in ${users}; do
    query="CALL ${user}_test_${testfun}();";

    if [ "$user" =  "haf_admin" ]; then
      pg_call="-U haf_admin -p $postgres_port -d $DB_NAME -v ON_ERROR_STOP=on -c"
    else
      pg_call="postgresql://${user}:test@localhost:$postgres_port/$DB_NAME --username=${user} -a -v ON_ERROR_STOP=on -c"
    fi

    if [ "${testfun}" = "error" ]; then
      psql ${pg_call} "${query}";
      evaluate_error_result $?
    else
      psql ${pg_call} "${query}";
      evaluate_result $?
    fi
  done

  if [ -n "${script_to_execute_after_testfun}" ]; then
    pg_call="-U haf_admin -p $postgres_port -d $DB_NAME -v ON_ERROR_STOP=on"
    psql ${pg_call} -c "UPDATE pg_extension SET extversion = '1.0' WHERE extname = 'hive_fork_manager';"
    update_extension
    evaluate_result $?
    # for testing hash functions we ned to add them after update which remove them
    psql ${pg_call} -f "${extension_path}/update.sql"
  fi
done

on_exit
psql -U haf_admin -p "$postgres_port" -d postgres -v ON_ERROR_STOP=on -c "DROP DATABASE \"$DB_NAME\"";

echo "PASSED";
trap - EXIT;
exit 0;

