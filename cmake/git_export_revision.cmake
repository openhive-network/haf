# Revisions for a source tree exported without .git, as AIDEV's publish builds one: a git archive of the landed
# commit with each submodule filled in at its gitlink. The landed commit comes from the AIDEV_COMMIT_SHA and
# AIDEV_COMMIT_DATE build arguments, each submodule's commit from the .aidev-submodules file at the tree's root
# ("<path> <commit>" per line, nested submodules by their full path). hive's GetGitRevisionDescription functions,
# which HAF and hive call for their revisions, are redefined to answer from them; hive's own include of the module
# is then a no-op. A tree with .git at its root, or a build that is given no AIDEV_COMMIT_SHA, keeps hive's functions.
INCLUDE( GetGitRevisionDescription )

IF( EXISTS "${CMAKE_SOURCE_DIR}/.git" OR NOT DEFINED ENV{AIDEV_COMMIT_SHA} )
  RETURN()
ENDIF()

FUNCTION( _haf_require_commit_hash name value )
  STRING( LENGTH "${value}" length )
  IF( NOT length EQUAL 40 OR NOT "${value}" MATCHES "^[0-9a-f]+$" )
    MESSAGE( FATAL_ERROR "${name} is not a full commit hash: '${value}'" )
  ENDIF()
ENDFUNCTION()

_haf_require_commit_hash( "AIDEV_COMMIT_SHA" "$ENV{AIDEV_COMMIT_SHA}" )

# hived tells its peers this date, and they estimate its last known hardfork from it, so a build never guesses it.
# The export carries only the landed commit's date; that commit records each submodule's gitlink, so its date is
# no earlier than theirs.
IF( NOT DEFINED ENV{AIDEV_COMMIT_DATE} )
  MESSAGE( FATAL_ERROR "The source tree has no .git and no AIDEV_COMMIT_DATE names the date of commit $ENV{AIDEV_COMMIT_SHA}" )
ENDIF()
EXECUTE_PROCESS(
  COMMAND date "--date=$ENV{AIDEV_COMMIT_DATE}" +%s
  OUTPUT_VARIABLE _haf_export_unix_timestamp
  RESULT_VARIABLE _haf_export_date_status
  OUTPUT_STRIP_TRAILING_WHITESPACE
)
IF( NOT _haf_export_date_status EQUAL 0 OR NOT "${_haf_export_unix_timestamp}" MATCHES "^[0-9]+$" )
  MESSAGE( FATAL_ERROR "AIDEV_COMMIT_DATE is not a date: '$ENV{AIDEV_COMMIT_DATE}'" )
ENDIF()

SET( _haf_export_submodule_paths )
SET( _haf_export_submodule_commits )
IF( EXISTS "${CMAKE_SOURCE_DIR}/.aidev-submodules" )
  FILE( STRINGS "${CMAKE_SOURCE_DIR}/.aidev-submodules" _haf_export_submodules )
  FOREACH( line IN LISTS _haf_export_submodules )
    IF( NOT line MATCHES "^([^ ]+) ([^ ]+)$" )
      MESSAGE( FATAL_ERROR ".aidev-submodules has a line that is not '<path> <commit>': '${line}'" )
    ENDIF()
    _haf_require_commit_hash( "The commit of submodule ${CMAKE_MATCH_1}" "${CMAKE_MATCH_2}" )
    LIST( APPEND _haf_export_submodule_paths "${CMAKE_MATCH_1}" )
    LIST( APPEND _haf_export_submodule_commits "${CMAKE_MATCH_2}" )
    # hive's libraries/vendor asks git itself for RocksDB's commit, to pick its preinstalled build: a .git holding
    # only HEAD is enough for git rev-parse HEAD to answer, in any submodule.
    IF( NOT EXISTS "${CMAKE_SOURCE_DIR}/${CMAKE_MATCH_1}/.git" )
      FILE( MAKE_DIRECTORY "${CMAKE_SOURCE_DIR}/${CMAKE_MATCH_1}/.git/objects" "${CMAKE_SOURCE_DIR}/${CMAKE_MATCH_1}/.git/refs" )
      FILE( WRITE "${CMAKE_SOURCE_DIR}/${CMAKE_MATCH_1}/.git/HEAD" "${CMAKE_MATCH_2}\n" )
    ENDIF()
  ENDFOREACH()
ENDIF()

SET_PROPERTY( GLOBAL PROPERTY HAF_EXPORT_COMMIT "$ENV{AIDEV_COMMIT_SHA}" )
SET_PROPERTY( GLOBAL PROPERTY HAF_EXPORT_UNIX_TIMESTAMP "${_haf_export_unix_timestamp}" )
SET_PROPERTY( GLOBAL PROPERTY HAF_EXPORT_SUBMODULE_PATHS "${_haf_export_submodule_paths}" )
SET_PROPERTY( GLOBAL PROPERTY HAF_EXPORT_SUBMODULE_COMMITS "${_haf_export_submodule_commits}" )

MESSAGE( STATUS "No .git in ${CMAKE_SOURCE_DIR}: revisions come from AIDEV_COMMIT_SHA $ENV{AIDEV_COMMIT_SHA} and .aidev-submodules" )

# The commit of the repository holding dir: the innermost submodule whose path contains it, else the landed commit.
FUNCTION( _haf_export_commit dir _hashvar )
  GET_PROPERTY( hash GLOBAL PROPERTY HAF_EXPORT_COMMIT )
  GET_PROPERTY( paths GLOBAL PROPERTY HAF_EXPORT_SUBMODULE_PATHS )
  GET_PROPERTY( commits GLOBAL PROPERTY HAF_EXPORT_SUBMODULE_COMMITS )
  FILE( RELATIVE_PATH relative "${CMAKE_SOURCE_DIR}" "${dir}" )
  SET( matched_length 0 )
  LIST( LENGTH paths count )
  IF( count GREATER 0 )
    MATH( EXPR last "${count} - 1" )
    FOREACH( index RANGE ${last} )
      LIST( GET paths ${index} path )
      STRING( LENGTH "${path}" length )
      STRING( FIND "${relative}/" "${path}/" position )
      IF( position EQUAL 0 AND length GREATER matched_length )
        LIST( GET commits ${index} hash )
        SET( matched_length ${length} )
      ENDIF()
    ENDFOREACH()
  ENDIF()
  SET( ${_hashvar} "${hash}" PARENT_SCOPE )
ENDFUNCTION()

FUNCTION( get_git_head_revision_dir start_dir _refspecvar _hashvar )
  _haf_export_commit( "${start_dir}" hash )
  # As for a detached HEAD: an export is of a commit, not of a branch.
  SET( ${_refspecvar} "" PARENT_SCOPE )
  SET( ${_hashvar} "${hash}" PARENT_SCOPE )
ENDFUNCTION()

FUNCTION( get_git_unix_timestamp _dir _var )
  GET_PROPERTY( timestamp GLOBAL PROPERTY HAF_EXPORT_UNIX_TIMESTAMP )
  SET( ${_var} "${timestamp}" PARENT_SCOPE )
ENDFUNCTION()

# What hive's git_describe answers for a history without tags: an export has no history at all.
FUNCTION( git_describe _dir _var )
  SET( ${_var} "unknown" PARENT_SCOPE )
ENDFUNCTION()
