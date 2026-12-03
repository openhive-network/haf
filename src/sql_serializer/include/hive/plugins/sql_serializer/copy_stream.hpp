#pragma once

#include <cstdint>
#include <string>

typedef struct pg_conn PGconn;

namespace hive { namespace plugins { namespace sql_serializer {

/**
 * Moves the rows of a COPY ... TO STDOUT started on source into a COPY ... FROM STDIN started on target, in the format
 * both were started with, row by row as PostgreSQL sends them, and ends both. Returns the number of rows target wrote.
 * A failure throws std::runtime_error: reading_what or writing_what, " failed: " and PostgreSQL's message.
 */
int64_t stream_copy_rows( PGconn* source, PGconn* target, const std::string& reading_what, const std::string& writing_what );

} } } // namespace hive::plugins::sql_serializer
