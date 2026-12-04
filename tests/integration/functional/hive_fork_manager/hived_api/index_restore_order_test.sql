-- hive.index_restore_order puts the indexes of one predicate one after another, those of the predicate with
-- the longest definition first, so that the sessions restoring the table build them at once and share
-- their scans of it: the three permlink indexes on comment operations come before an index of another
-- predicate whose definition is longer than the shortest of them. hive.proc_restore_indexes builds them all.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE INDEX test_permlink_parent_author ON hafd.operations ( ( body_value ->> 'permlink' ), ( body_value ->> 'parent_author' ) ) WHERE op_type_id = 1;
    CREATE INDEX test_permlink_author ON hafd.operations ( ( body_value ->> 'permlink' ), ( body_value ->> 'author' ) ) WHERE op_type_id = 1;
    CREATE INDEX test_permlink ON hafd.operations ( ( body_value ->> 'permlink' ) ) WHERE op_type_id = 1;
    CREATE INDEX test_voter_author ON hafd.operations ( ( body_value ->> 'voter' ), ( body_value ->> 'author' ) ) WHERE op_type_id = 0;
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();

    ASSERT ( SELECT length( command ) FROM hafd.indexes_constraints WHERE index_constraint_name = 'test_voter_author' )
         > ( SELECT length( command ) FROM hafd.indexes_constraints WHERE index_constraint_name = 'test_permlink' ),
        'The index of another predicate is not longer than the shortest permlink index';
    ASSERT ( SELECT length( command ) FROM hafd.indexes_constraints WHERE index_constraint_name = 'test_voter_author' )
         < ( SELECT length( command ) FROM hafd.indexes_constraints WHERE index_constraint_name = 'test_permlink_parent_author' ),
        'The index of another predicate is not shorter than the longest permlink index';

    CREATE TABLE public.restore_order AS
    SELECT array_agg( index_constraint_name ORDER BY hive.index_restore_order( table_name, command ), index_constraint_name ) AS names
    FROM hafd.indexes_constraints
    WHERE table_name = 'hafd.operations' AND index_constraint_name LIKE 'test\_%';
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
BEGIN
    CALL hive.proc_restore_indexes( 'hafd.operations' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __names TEXT[] := ( SELECT names FROM public.restore_order );
BEGIN
    ASSERT __names = ARRAY[ 'test_permlink_parent_author', 'test_permlink_author', 'test_permlink', 'test_voter_author' ],
        format( 'The indexes of one predicate are not restored one after another: %s', __names );
    ASSERT hive.index_restore_predicate( 'CREATE INDEX a ON hafd.operations USING btree (id)' ) IS NULL,
        'An index of every row has a predicate';
    ASSERT NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints WHERE table_name = 'hafd.operations' AND is_foreign_key = FALSE AND status != 'created' ),
        'Not every index of hafd.operations was restored';
    ASSERT ( SELECT count(*) FROM pg_index i
             WHERE i.indexrelid IN ( 'hafd.test_permlink_parent_author'::regclass, 'hafd.test_permlink_author'::regclass
                                   , 'hafd.test_permlink'::regclass, 'hafd.test_voter_author'::regclass ) AND i.indisvalid ) = 4,
        'A test index of hafd.operations is missing or invalid';
END;
$BODY$
;
