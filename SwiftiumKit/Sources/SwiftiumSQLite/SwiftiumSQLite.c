#include "SwiftiumSQLite.h"

int swiftium_sqlite_defensive(sqlite3 *database) {
    int enabled = 0;
    int result = sqlite3_db_config(database, SQLITE_DBCONFIG_DEFENSIVE, 1, &enabled);
    return result == SQLITE_OK && enabled == 1 ? SQLITE_OK : SQLITE_ERROR;
}
