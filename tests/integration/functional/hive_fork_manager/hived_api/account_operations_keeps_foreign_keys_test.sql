-- hive.account_operations_keeps_foreign_keys: the partitioned hafd.account_operations keeps its foreign keys from
-- PostgreSQL 18 on, which takes NOT VALID foreign keys on a partitioned table, and has none below it; the install added
-- them exactly when the server keeps them.

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    ASSERT hive.is_account_operations_partitioned(), 'hafd.account_operations of a new database is not partitioned';
    ASSERT NOT hive.account_operations_keeps_foreign_keys( 170000 ), 'The partitioned hafd.account_operations keeps its foreign keys on PostgreSQL 17.0';
    ASSERT NOT hive.account_operations_keeps_foreign_keys( 170012 ), 'The partitioned hafd.account_operations keeps its foreign keys on PostgreSQL 17.12';
    ASSERT hive.account_operations_keeps_foreign_keys( 180000 ), 'The partitioned hafd.account_operations has no foreign keys on PostgreSQL 18.0';
    ASSERT hive.account_operations_keeps_foreign_keys( 190001 ), 'The partitioned hafd.account_operations has no foreign keys on PostgreSQL 19.1';
    ASSERT hive.account_operations_keeps_foreign_keys() = ( current_setting( 'server_version_num' )::INTEGER >= 180000 ),
        'hive.account_operations_keeps_foreign_keys() does not decide on the version of the current server';

    ASSERT ( SELECT array_agg( conname::TEXT ORDER BY conname ) FROM pg_constraint
             WHERE conrelid = 'hafd.account_operations'::regclass AND contype = 'f' ) IS NOT DISTINCT FROM
           CASE WHEN hive.account_operations_keeps_foreign_keys()
                THEN ARRAY[ 'hive_account_operations_fk_1', 'hive_account_operations_fk_2', 'hive_account_operations_fk_3' ] END,
        'The install did not add the foreign keys of hafd.account_operations exactly when the server keeps them';
    ASSERT NOT EXISTS( SELECT 1 FROM pg_constraint WHERE conrelid = 'hafd.account_operations'::regclass AND contype = 'f' AND convalidated ),
        'A foreign key of hafd.account_operations is validated';
END;
$BODY$
;
