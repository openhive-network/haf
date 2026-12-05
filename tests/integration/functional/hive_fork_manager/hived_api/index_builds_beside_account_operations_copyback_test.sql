-- Once every range of the reorder of hafd.account_operations is sorted and until its copy-back commits
-- (hive.is_account_operations_copyback_running), another table builds no index beyond those
-- hive.index_builds_beside_account_operations_reorder allows, here one: its partial indexes wait for the
-- copy-back too. With hive.index_builds_beside_account_operations_copyback set, it also builds as many
-- partial indexes at once beside them (hive.claim_partial_index_build_slot), none with '0', and
-- hive.restore_next_index on such a slot builds only a partial index, never a full one. hafd.operations, which
-- builds three indexes at once beside the reorder's sort by default, builds only one beside the copy-back.
-- On the plain hafd.account_operations of a database created before the table was partitioned (test.make_account_operations_plain).

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    CREATE EXTENSION IF NOT EXISTS dblink;
    CREATE INDEX test_operations_partial_idx ON hafd.operations ( op_type_id ) WHERE op_type_id = 1;
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();
    PERFORM test.make_account_operations_plain();

    CREATE TABLE public.slots(
          copyback_without_lock BOOLEAN
        , copyback_before_staging BOOLEAN
        , copyback_while_sorting BOOLEAN
        , copyback_once_sorted BOOLEAN
        , default_partial_build BOOLEAN
        , default_next_index BOOLEAN
        , first_partial_build BOOLEAN
        , second_partial_build BOOLEAN
        , third_partial_build BOOLEAN
        , account_operations_partial_build BOOLEAN
        , partial_build_of_none BOOLEAN
        , next_index_beside_full_build BOOLEAN
        , built_beside_full_build TEXT[]
        , next_index_with_partials_built BOOLEAN
        , partial_build_while_sorting BOOLEAN
        , default_builds_while_sorting BOOLEAN[]
        , default_build_beside_copyback BOOLEAN
        , copyback_after_copyback BOOLEAN
        , operations_missing BIGINT
    );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_when()
LANGUAGE 'plpgsql'
    AS
$BODY$
DECLARE
    __connection TEXT := format( 'dbname=%s user=%s port=%s host=%s'
        , current_database(), current_user, current_setting( 'port' )
        , split_part( current_setting( 'unix_socket_directories' ), ',', 1 ) );
BEGIN
    -- the constraints of hafd.operations come before its plain indexes
    WHILE EXISTS( SELECT 1 FROM hafd.indexes_constraints
                  WHERE table_name = 'hafd.operations' AND is_foreign_key = FALSE AND status = 'missing' AND is_constraint ) LOOP
        PERFORM hive.restore_next_index( 'hafd.operations' );
    END LOOP;
    PERFORM hive.prepare_account_operations_reorder();
    INSERT INTO public.slots( copyback_without_lock ) VALUES ( hive.is_account_operations_copyback_running() );
    PERFORM hive.drop_account_operations_reorder_tables();
    COMMIT;

    PERFORM dblink_connect( 'restorer', __connection );
    PERFORM dblink_connect( 'builder1', __connection );
    PERFORM dblink_connect( 'builder2', __connection );
    PERFORM dblink_connect( 'builder3', __connection );
    PERFORM dblink_connect( 'default1', __connection );
    PERFORM dblink_connect( 'default2', __connection );
    PERFORM dblink_exec( 'builder1', 'SET hive.index_builds_beside_account_operations_reorder = ''1''' );
    PERFORM dblink_exec( 'builder2', 'SET hive.index_builds_beside_account_operations_reorder = ''1''' );
    PERFORM dblink_exec( 'builder3', 'SET hive.index_builds_beside_account_operations_reorder = ''1''' );
    -- as hived's restore of hafd.account_operations holds it
    PERFORM * FROM dblink( 'restorer', 'SELECT pg_advisory_lock( hive.index_restore_lock_key( ''hafd.account_operations'' ) )' ) AS t( r TEXT );
    UPDATE public.slots SET copyback_before_staging = hive.is_account_operations_copyback_running();
    PERFORM hive.prepare_account_operations_reorder();
    COMMIT;
    UPDATE public.slots SET copyback_while_sorting = hive.is_account_operations_copyback_running();
    -- builder1 holds the only full slot of hafd.operations until its transaction ends
    PERFORM dblink_exec( 'builder1', 'BEGIN' );
    PERFORM * FROM dblink( 'builder1', 'SELECT hive.claim_index_build_slot( ''hafd.operations'' )' ) AS t( r BOOLEAN );
    UPDATE public.slots SET
        partial_build_while_sorting = ( SELECT r FROM dblink( 'builder2', 'SELECT hive.claim_partial_index_build_slot( ''hafd.operations'' )' ) AS t( r BOOLEAN ) );
    -- default1 and default2, on the default slots of hafd.operations, hold the two beside builder1's
    PERFORM dblink_exec( 'default1', 'BEGIN' );
    PERFORM dblink_exec( 'default2', 'BEGIN' );
    UPDATE public.slots SET default_builds_while_sorting = ARRAY[
          ( SELECT r FROM dblink( 'default1', 'SELECT hive.claim_index_build_slot( ''hafd.operations'' )' ) AS t( r BOOLEAN ) )
        , ( SELECT r FROM dblink( 'default2', 'SELECT hive.claim_index_build_slot( ''hafd.operations'' )' ) AS t( r BOOLEAN ) ) ];
    PERFORM dblink_exec( 'default1', 'COMMIT' );
    PERFORM dblink_exec( 'default2', 'COMMIT' );
    COMMIT;

    WHILE hive.do_account_operations_reorder_step() LOOP
        COMMIT;
    END LOOP;
    COMMIT;
    UPDATE public.slots SET copyback_once_sorted = hive.is_account_operations_copyback_running();
    UPDATE public.slots SET
        default_build_beside_copyback = ( SELECT r FROM dblink( 'default1', 'SELECT hive.claim_index_build_slot( ''hafd.operations'' )' ) AS t( r BOOLEAN ) );
    COMMIT;

    UPDATE public.slots SET
          default_partial_build = ( SELECT r FROM dblink( 'builder2', 'SELECT hive.claim_partial_index_build_slot( ''hafd.operations'' )' ) AS t( r BOOLEAN ) )
        , default_next_index = ( SELECT r FROM dblink( 'builder3', 'SELECT hive.restore_next_index( ''hafd.operations'' )' ) AS t( r BOOLEAN ) );
    COMMIT;

    PERFORM dblink_exec( 'builder2', 'SET hive.index_builds_beside_account_operations_copyback = ''2''' );
    PERFORM dblink_exec( 'builder3', 'SET hive.index_builds_beside_account_operations_copyback = ''2''' );
    PERFORM set_config( 'hive.index_builds_beside_account_operations_copyback', '2', FALSE );
    -- builder2 and builder3 hold both partial slots until their transactions end
    PERFORM dblink_exec( 'builder2', 'BEGIN' );
    PERFORM dblink_exec( 'builder3', 'BEGIN' );
    UPDATE public.slots SET
          first_partial_build = ( SELECT r FROM dblink( 'builder2', 'SELECT hive.claim_partial_index_build_slot( ''hafd.operations'' )' ) AS t( r BOOLEAN ) )
        , second_partial_build = ( SELECT r FROM dblink( 'builder3', 'SELECT hive.claim_partial_index_build_slot( ''hafd.operations'' )' ) AS t( r BOOLEAN ) );
    UPDATE public.slots SET
          third_partial_build = hive.claim_partial_index_build_slot( 'hafd.operations' )
        , account_operations_partial_build = hive.claim_partial_index_build_slot( 'hafd.account_operations' );
    COMMIT;
    PERFORM dblink_exec( 'builder2', 'COMMIT' );
    PERFORM dblink_exec( 'builder3', 'COMMIT' );
    PERFORM dblink_exec( 'builder3', 'SET hive.index_builds_beside_account_operations_copyback = ''0''' );
    UPDATE public.slots SET
        partial_build_of_none = ( SELECT r FROM dblink( 'builder3', 'SELECT hive.claim_partial_index_build_slot( ''hafd.operations'' )' ) AS t( r BOOLEAN ) );
    COMMIT;

    UPDATE public.slots SET
        next_index_beside_full_build = ( SELECT r FROM dblink( 'builder2', 'SELECT hive.restore_next_index( ''hafd.operations'' )' ) AS t( r BOOLEAN ) );
    UPDATE public.slots SET built_beside_full_build = (
        SELECT array_agg( index_constraint_name ORDER BY index_constraint_name ) FROM hafd.indexes_constraints
        WHERE table_name = 'hafd.operations' AND is_foreign_key = FALSE AND NOT is_constraint AND status <> 'missing' );
    UPDATE public.slots SET
        next_index_with_partials_built = ( SELECT r FROM dblink( 'builder2', 'SELECT hive.restore_next_index( ''hafd.operations'' )' ) AS t( r BOOLEAN ) );
    PERFORM dblink_exec( 'builder1', 'COMMIT' );
    COMMIT;

    -- as the copy-back drops the staging table when it commits
    PERFORM hive.drop_account_operations_reorder_tables();
    UPDATE public.slots SET copyback_after_copyback = hive.is_account_operations_copyback_running();
    COMMIT;

    CALL hive.proc_restore_indexes( 'hafd.operations' );
    UPDATE public.slots SET operations_missing = (
        SELECT count(*) FROM hafd.indexes_constraints WHERE table_name = 'hafd.operations' AND is_foreign_key = FALSE AND status <> 'created' );
    COMMIT;

    PERFORM * FROM dblink( 'restorer', 'SELECT pg_advisory_unlock( hive.index_restore_lock_key( ''hafd.account_operations'' ) )' ) AS t( r TEXT );
    PERFORM dblink_disconnect( 'restorer' );
    PERFORM dblink_disconnect( 'builder1' );
    PERFORM dblink_disconnect( 'builder2' );
    PERFORM dblink_disconnect( 'builder3' );
    PERFORM dblink_disconnect( 'default1' );
    PERFORM dblink_disconnect( 'default2' );
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_error()
LANGUAGE 'plpgsql'
    AS
$BODY$
BEGIN
    PERFORM set_config( 'hive.index_builds_beside_account_operations_copyback', 'many', FALSE );
    PERFORM hive.index_builds_beside_account_operations_copyback();
END;
$BODY$
;

CREATE OR REPLACE PROCEDURE haf_admin_test_then()
        LANGUAGE 'plpgsql'
AS
$BODY$
DECLARE
    __slots RECORD;
BEGIN
    SELECT * INTO __slots FROM public.slots;
    ASSERT NOT __slots.copyback_without_lock, 'The copy-back runs without the restore of hafd.account_operations';
    ASSERT NOT __slots.copyback_before_staging, 'The copy-back runs before the reorder is prepared';
    ASSERT NOT __slots.copyback_while_sorting, 'The copy-back counts as running alone while ranges are unsorted';
    ASSERT NOT __slots.partial_build_while_sorting, 'A partial build was let beside the reorder while ranges are unsorted';
    ASSERT __slots.default_builds_while_sorting = ARRAY[ TRUE, TRUE ],
        format( 'hafd.operations does not build three indexes at once beside the sort by default: %s', __slots.default_builds_while_sorting );
    ASSERT __slots.copyback_once_sorted, 'The copy-back does not run once every range is sorted';
    ASSERT NOT __slots.default_build_beside_copyback, 'hafd.operations built a second index beside the copy-back by default';
    ASSERT NOT __slots.default_partial_build, 'A partial build of hafd.operations was let beside the copy-back by default';
    ASSERT NOT __slots.default_next_index, 'hive.restore_next_index built an index beside the copy-back, past the cap of one';
    ASSERT __slots.first_partial_build, 'The first of two partial builds of hafd.operations set beside the copy-back was held back';
    ASSERT __slots.second_partial_build, 'The second of two partial builds of hafd.operations set beside the copy-back was held back';
    ASSERT NOT __slots.third_partial_build, 'A third partial build of hafd.operations was let beside the copy-back with two set';
    ASSERT NOT __slots.account_operations_partial_build, 'hafd.account_operations took a partial slot';
    ASSERT NOT __slots.partial_build_of_none, 'A partial build was let beside the copy-back with hive.index_builds_beside_account_operations_copyback = 0';
    ASSERT __slots.next_index_beside_full_build, 'hive.restore_next_index built no partial index beside the copy-back';
    ASSERT __slots.built_beside_full_build = ARRAY[ 'test_operations_partial_idx' ],
        format( 'hive.restore_next_index on a partial slot built %s, not only the partial index', __slots.built_beside_full_build );
    ASSERT NOT __slots.next_index_with_partials_built, 'hive.restore_next_index on a partial slot built a full index';
    ASSERT NOT __slots.copyback_after_copyback, 'The copy-back still runs once its tables are dropped';
    ASSERT __slots.operations_missing = 0, 'The restore of hafd.operations did not build every index beside the reorder';
END;
$BODY$
;
