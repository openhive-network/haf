#include <hive/plugins/sql_serializer/copy_stream.hpp>

#include <libpq-fe.h>

#include <memory>
#include <stdexcept>

namespace hive { namespace plugins { namespace sql_serializer {

int64_t stream_copy_rows( PGconn* source, PGconn* target, const std::string& reading_what, const std::string& writing_what )
{
  using pg_result_ptr = std::unique_ptr< PGresult, decltype( &PQclear ) >;

  for ( ;; )
  {
    char* data = nullptr;
    const int length = PQgetCopyData( source, &data, 0 );
    if ( length == -1 )
      break;
    if ( length < 0 )
      throw std::runtime_error( reading_what + " failed: " + PQerrorMessage( source ) );
    const bool sent = PQputCopyData( target, data, length ) == 1;
    PQfreemem( data );
    if ( !sent )
      throw std::runtime_error( writing_what + " failed: " + PQerrorMessage( target ) );
  }

  const pg_result_ptr read( PQgetResult( source ), &PQclear );
  if ( PQresultStatus( read.get() ) != PGRES_COMMAND_OK )
    throw std::runtime_error( reading_what + " failed: " + PQerrorMessage( source ) );
  if ( PQputCopyEnd( target, nullptr ) != 1 )
    throw std::runtime_error( writing_what + " failed: " + PQerrorMessage( target ) );
  const pg_result_ptr written( PQgetResult( target ), &PQclear );
  if ( PQresultStatus( written.get() ) != PGRES_COMMAND_OK )
    throw std::runtime_error( writing_what + " failed: " + PQerrorMessage( target ) );
  return std::stoll( PQcmdTuples( written.get() ) );
}

} } } // namespace hive::plugins::sql_serializer
