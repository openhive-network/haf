-- hive.index_restore_order on the indexes of hafd.operations as hafbe registers them with
-- hive.register_index_dependency, which stores the commands lowercased: hive_operations_op_type_id_block_num,
-- of every row in random key order, is claimed first (hive.index_restore_rank 0); then the three
-- comment_search_permlink* indexes, of different predicates, are a group (hive.index_restore_group) of the most
-- work among those reading the operation body, so the sessions restoring the table claim them next and one after
-- another, also with hafbe's block search indexes registered, which read the operation body as well; the indexes
-- of every row in block order come after those. The partial indexes that do not read the operation body, as
-- hive.register_op_type_partial_index and hive.register_custom_json_type_index register them, are one group
-- ('partial'), claimed last and together, the one of the most operation types first.
-- hive.proc_restore_indexes builds them all.

CREATE OR REPLACE PROCEDURE haf_admin_test_given()
        LANGUAGE 'plpgsql'
AS
$BODY$
BEGIN
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible();
    CREATE SCHEMA test_app;
    PERFORM hive.app_create_context( _name => 'hafbe_app', _schema => 'test_app' );

    PERFORM hive.register_index_dependency( 'hafbe_app', $cmd$
    CREATE INDEX IF NOT EXISTS hive_operations_comment_search_permlink ON hafd.operations USING btree
    (
        (body_value ->>'author'),
        hafd.operation_id_to_block_num(id) DESC
    )
    WHERE op_type_id = 1
    $cmd$ );
    PERFORM hive.register_index_dependency( 'hafbe_app', $cmd$
    CREATE INDEX IF NOT EXISTS hive_operations_comment_search_permlink_parent_author ON hafd.operations USING btree
    (
        (body_value ->>'author'),
        (body_value ->>'parent_author'),
        hafd.operation_id_to_block_num(id) DESC
    )
    WHERE op_type_id = 1
    $cmd$ );
    PERFORM hive.register_index_dependency( 'hafbe_app', $cmd$
    CREATE INDEX IF NOT EXISTS hive_operations_comment_search_permlink_author ON hafd.operations USING btree
    (
        (body_value ->>'author'),
        (body_value ->>'permlink')
    )
    WHERE op_type_id IN (0, 1, 17, 19, 51, 52, 53, 61, 63, 72, 73)
    $cmd$ );

    CREATE TABLE public.restore_order AS
    SELECT array_agg( index_constraint_name ORDER BY hive.index_restore_order( table_name, command ), index_constraint_name ) AS names
         , NULL::TEXT[] AS names_with_blocksearch
         , NULL::TEXT[] AS names_with_partial
    FROM hafd.indexes_constraints
    WHERE table_name = 'hafd.operations' AND is_index AND NOT is_constraint AND NOT is_foreign_key;

    -- hafbe's blocksearch_indexes
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_vote_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 0$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 1$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_parent_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'parent_author'), jsonb_extract_path_text(body_value,'parent_permlink')) WHERE op_type_id = 1$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_delete_comment_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id IN (17, 73)$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_options_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 19$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_author_reward_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 51$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_curation_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 52$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_benefactor_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 63$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_payout_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 61$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_comment_reward_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 53$idx$);
    PERFORM hive.register_index_dependency('hafbe_app',
      $idx$CREATE INDEX IF NOT EXISTS hive_operations_effective_vote_author_permlink ON hafd.operations USING btree (jsonb_extract_path_text(body_value,'author'), jsonb_extract_path_text(body_value,'permlink')) WHERE op_type_id = 72$idx$);

    UPDATE public.restore_order SET names_with_blocksearch = (
        SELECT array_agg( index_constraint_name ORDER BY hive.index_restore_order( table_name, command ), index_constraint_name )
        FROM hafd.indexes_constraints
        WHERE table_name = 'hafd.operations' AND is_index AND NOT is_constraint AND NOT is_foreign_key );

    PERFORM hive.register_index_dependency( 'hafbe_app', hive.op_type_partial_index_command( ARRAY[ 0 ]::SMALLINT[] ) );
    PERFORM hive.register_index_dependency( 'hafbe_app', hive.op_type_partial_index_command( ARRAY[ 17, 61, 72 ]::SMALLINT[] ) );
    PERFORM hive.register_index_dependency( 'hafbe_app',
      'CREATE INDEX IF NOT EXISTS hive_operations_custom_json_block_num_2_5_idx ON hafd.operations (hafd.operation_id_to_block_num(id)) WHERE custom_json_type_id IN (2,5)' );

    UPDATE public.restore_order SET names_with_partial = (
        SELECT array_agg( index_constraint_name ORDER BY hive.index_restore_order( table_name, command ), index_constraint_name )
        FROM hafd.indexes_constraints
        WHERE table_name = 'hafd.operations' AND is_index AND NOT is_constraint AND NOT is_foreign_key );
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
    __order RECORD;
    __trio TEXT[] := ARRAY[ 'hive_operations_comment_search_permlink_author'
                          , 'hive_operations_comment_search_permlink_parent_author'
                          , 'hive_operations_comment_search_permlink' ];
    __partial TEXT[] := ARRAY[ 'hive_operations_op_types_0_idx'
                             , 'hive_operations_op_types_17_61_72_idx'
                             , 'hive_operations_custom_json_block_num_2_5_idx' ];
    __partial_count INTEGER;
BEGIN
    SELECT * INTO __order FROM public.restore_order;
    ASSERT ( SELECT bool_and( command = lower( command ) ) FROM hafd.indexes_constraints
             WHERE contexts @> ARRAY[ ( SELECT id FROM hafd.contexts WHERE name = 'hafbe_app' ) ] ),
        'The registered commands are not stored lowercased';
    ASSERT __order.names[ 1 ] = 'hive_operations_op_type_id_block_num',
        format( 'The index of every row in random key order is not claimed first: %s', __order.names );
    ASSERT __order.names[ 2:4 ] = __trio,
        format( 'The comment_search_permlink indexes are not claimed next and together: %s', __order.names );
    ASSERT __order.names[ 5:6 ] <@ ARRAY[ 'hive_operations_block_num_id_idx', 'hive_operations_block_num_trx_in_block_idx' ]
       AND cardinality( __order.names ) = 6,
        format( 'The indexes of every row in block order are not claimed after those reading the operation body: %s', __order.names );
    ASSERT __order.names_with_blocksearch[ 2:4 ] = __trio,
        format( 'The comment_search_permlink indexes are not claimed together beside the block search indexes: %s', __order.names_with_blocksearch );
    ASSERT __order.names_with_blocksearch[ 5 ] = 'hive_operations_delete_comment_author_permlink',
        format( 'The block search index of two operation types is not claimed before those of one: %s', __order.names_with_blocksearch );
    __partial_count := cardinality( __order.names_with_partial ) - cardinality( __order.names_with_blocksearch );
    ASSERT __partial_count = 3,
        format( 'The partial indexes were not registered: %s', __order.names_with_partial );
    ASSERT __order.names_with_partial[ 1:cardinality( __order.names_with_blocksearch ) ] = __order.names_with_blocksearch,
        format( 'The partial indexes are not claimed after every other index: %s', __order.names_with_partial );
    ASSERT __order.names_with_partial[ cardinality( __order.names_with_blocksearch ) + 1 ] = 'hive_operations_op_types_17_61_72_idx',
        format( 'The partial index of the most operation types is not claimed first of its group: %s', __order.names_with_partial );
    ASSERT __order.names_with_partial[ cardinality( __order.names_with_blocksearch ) + 1 : ] @> __partial,
        format( 'The partial indexes are not claimed together: %s', __order.names_with_partial );
    ASSERT ( SELECT array_agg( DISTINCT hive.index_restore_group( table_name, command ) ) FROM hafd.indexes_constraints
             WHERE index_constraint_name = ANY( __partial ) ) = ARRAY[ 'partial' ],
        'The partial indexes of different names are not one group';
    ASSERT ( SELECT bool_and( hive.index_restore_group_cost( table_name, 2, 'partial' ) = 5 ) FROM hafd.indexes_constraints
             WHERE index_constraint_name = ANY( __partial ) ),
        'The cost of the partial group is not the sum of its indexes';
    ASSERT hive.index_restore_group( 'hafd.operations', ( SELECT command FROM hafd.indexes_constraints WHERE index_constraint_name = 'hive_operations_delete_comment_author_permlink' ) )
           = 'hive_operations_delete_comment_author_permlink',
        'A partial index that reads the operation body is put in the partial group';

    ASSERT hive.index_restore_rank( 'hafd.operations', ( SELECT command FROM hafd.indexes_constraints WHERE index_constraint_name = 'hive_operations_block_num_id_idx' ) ) = 2,
        'An index of every row in block order is not ranked after those reading the operation body';
    ASSERT hive.index_restore_rank( 'hafd.operations', 'create index a on hafd.operations (id) where op_type_id = 1' ) = 3,
        'A partial index is not ranked last';

    ASSERT hive.index_restore_predicate( 'create index a on hafd.operations using btree (id) where op_type_id = 1' ) = 'op_type_id = 1',
        'No predicate in a lowercase command';
    ASSERT hive.index_restore_predicate( 'CREATE INDEX a ON hafd.operations USING btree (id) WHERE (op_type_id = 1)' ) = '(op_type_id = 1)',
        'No predicate in an uppercase command';
    ASSERT hive.index_restore_predicate( 'CREATE INDEX a ON hafd.operations USING btree (id)' ) IS NULL,
        'An index of every row has a predicate';
    ASSERT hive.index_restore_cost( 'CREATE INDEX a ON hafd.operations USING btree (id) WHERE (op_type_id = ANY (ARRAY[0, 1, 17]))' ) = 3,
        'The operation types of a predicate as pg_get_indexdef writes it are not counted';
    ASSERT hive.index_restore_cost( 'create index a on hafd.operations ((body_value ->> ''a''), (body_value ->> ''b'')) where op_type_id in (0, 1)' ) = 4,
        'The decodes of the operation body are not counted';
    ASSERT hive.index_restore_cost( 'CREATE INDEX a ON hafd.operations USING btree (id)' ) > hive.index_restore_cost( 'CREATE INDEX a ON hafd.operations USING btree (id) WHERE (op_type_id = ANY (ARRAY[0, 1, 17]))' ),
        'An index of every row costs no more than a partial one';

    ASSERT NOT EXISTS( SELECT 1 FROM hafd.indexes_constraints WHERE table_name = 'hafd.operations' AND is_foreign_key = FALSE AND status != 'created' ),
        'Not every index of hafd.operations was restored';
    ASSERT ( SELECT count(*) FROM pg_index i
             WHERE i.indexrelid = ANY( ARRAY( SELECT ( 'hafd.' || n )::regclass FROM unnest( __order.names_with_partial ) n ) ) AND i.indisvalid )
         = cardinality( __order.names_with_partial ),
        'An index of hafd.operations is missing or invalid';
END;
$BODY$
;
