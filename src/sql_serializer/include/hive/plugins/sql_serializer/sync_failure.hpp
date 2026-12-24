#pragma once

#include <hive/plugins/sql_serializer/exit_codes.hpp>

#include <hive/utilities/failure_exit.hpp>

#include <appbase/application.hpp>

namespace hive { namespace plugins { namespace sql_serializer {

/// Stops hived with SYNC_FAILED_EXIT_CODE because of a failure, unless hived is already stopping. Returns whether it did.
/// Stopping causes failures itself: indexes_interruptor cancels the index queries, and not every caller reports a
/// cancelled query with its sqlstate. A failure before the stop has recorded its code by the time the stop is visible.
inline bool end_hived_after_sync_failure( appbase::application& app )
{
  if ( app.is_interrupt_request() )
    return false;

  hive::utilities::request_failure_exit( app, SYNC_FAILED_EXIT_CODE );
  return true;
}

} } } // hive::plugins::sql_serializer
