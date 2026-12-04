ADD_UNIT_TESTS( sql_serializer )

TARGET_INCLUDE_DIRECTORIES(
        ${test_target}
        PUBLIC
        "${CMAKE_SOURCE_DIR}/hive/libraries/protocol/include"
        "${CMAKE_BINARY_DIR}/hive/libraries/protocol/include"
        "${CMAKE_SOURCE_DIR}/hive/libraries/chain/include"
        "${CMAKE_SOURCE_DIR}/hive/libraries/utilities/include"
        "${CMAKE_SOURCE_DIR}/hive/libraries/appbase/include"
        "${CMAKE_SOURCE_DIR}/src/sql_serializer/include"
)

TARGET_LINK_LIBRARIES( ${test_target} PRIVATE sql_serializer_plugin )

# In hive's shared-library variant fc links Boost.Test's shared library where one is installed, which, unlike the static
# one, gives the test its main only when it is compiled with BOOST_TEST_DYN_LINK
GET_TARGET_PROPERTY( boost_libraries SHARED_BOOST INTERFACE_LINK_LIBRARIES )
IF( HIVE_BUILD_SHARED_LIBS AND boost_libraries MATCHES "unit_test_framework[^;]*\\.so" )
    TARGET_COMPILE_DEFINITIONS( ${test_target} PRIVATE BOOST_TEST_DYN_LINK )
ENDIF()
