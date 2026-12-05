file(GLOB HEADERS "include/hive/plugins/sql_serializer/*.hpp")

SET (ORIGINAL_LIB_SUFFIXES ${CMAKE_FIND_LIBRARY_SUFFIXES})
set (CMAKE_FIND_LIBRARY_SUFFIXES .a)

FIND_LIBRARY(PQXX_LIB pqxx REQUIRED) #Static version is preferred over shared one to eliminate libstdc++ runtime deps

SET (CMAKE_FIND_LIBRARY_SUFFIXES ${ORIGINAL_LIB_SUFFIXES})

FIND_LIBRARY(PQ_LIB pq REQUIRED)

# hived builds this plugin in its own tree, where PostgreSQL_INCLUDE_DIRS is not set; indexes_controler.cpp
# and operation_stage.cpp use libpq directly for COPY FREEZE
FIND_PATH(PQ_INCLUDE_DIR libpq-fe.h PATH_SUFFIXES postgresql REQUIRED)

# A shared library of its own in hive's shared-library variant, so that a HAF-only change leaves hive's libraries as they are
ADD_LIBRARY(
    sql_serializer_plugin
    ${HIVE_LIBRARY_TYPE}
    sql_serializer.cpp
    data_processor.cpp
    end_massive_sync_processor.cpp
    block_num_rendezvous_trigger.cpp
    data_2_sql_tuple_base.cpp
    reindex_data_dumper.cpp
    tables_descriptions.cpp
    livesync_data_dumper.cpp
    queries_commit_data_processor.cpp
    string_data_processor.cpp
    indexation_state.cpp
    accounts_collector.cpp
    indexes_controler.cpp
    indexes_interruptor.cpp
    blockchain_data_filter.cpp
    filter_collector.cpp
    all_accounts_dumper.cpp
    write_ahead_log.cpp
    vacuum_cleaner.cpp
    massive_sync_vacuum.cpp
    massive_sync_lead.cpp
    massive_sync_release.cpp
    massive_sync_pacing_rule.cpp
    massive_sync_pacing.cpp
    operation_stage.cpp
    copy_stream.cpp
    contexts_compactor.cpp
    account_operations_recluster.cpp
    ${HEADERS}
)

IF( HIVE_BUILD_SHARED_LIBS )
    # The static libpqxx is not position independent, so no shared library can take it in: the executables loading the
    # plugin (hived) do, and export its symbols to the plugin
    target_link_libraries( sql_serializer_plugin
        PUBLIC chain_plugin hive_chain hive_protocol transaction_controllers
        INTERFACE $<$<STREQUAL:$<TARGET_PROPERTY:TYPE>,EXECUTABLE>:${PQXX_LIB}>
        PUBLIC ${PQ_LIB} )
ELSE()
    target_link_libraries( sql_serializer_plugin chain_plugin hive_chain hive_protocol transaction_controllers ${PQXX_LIB} ${PQ_LIB} )
ENDIF()

target_include_directories(
    sql_serializer_plugin
    PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include"
    PRIVATE "${PostgreSQL_INCLUDE_DIRS}" "${PQ_INCLUDE_DIR}" "${HAF_DIRECTORY}/common_includes/include" "${HAF_DIRECTORY}/src/transaction_controllers/include"
)

if( CLANG_TIDY_EXE )
   set_target_properties(
      sql_serializer_plugin PROPERTIES
      CXX_CLANG_TIDY "${DO_CLANG_TIDY}"
   )
endif( CLANG_TIDY_EXE )

install( TARGETS
    sql_serializer_plugin

    RUNTIME DESTINATION bin
    LIBRARY DESTINATION lib
    ARCHIVE DESTINATION lib
)
