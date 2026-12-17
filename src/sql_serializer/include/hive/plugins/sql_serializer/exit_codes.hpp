#pragma once

namespace hive { namespace plugins { namespace sql_serializer {

/// hived's exit status when HAF stops it because it failed to write the blockchain data to the database
constexpr int SYNC_FAILED_EXIT_CODE = 90;

/// hived's exit status when HAF refuses to resume an interrupted massive sync over P2P; a restart is refused again
constexpr int RESUME_REFUSED_EXIT_CODE = 91;

} } } // hive::plugins::sql_serializer
