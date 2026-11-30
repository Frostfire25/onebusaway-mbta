package org.onebusaway.mbta.dbauth;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.ResultSetMetaData;
import java.sql.Statement;
import java.util.Properties;

/**
 * Signs in to the database exactly as the server does (JDBC_URL, JDBC_USER
 * and, if set, JDBC_PASSWORD) and runs one statement. The database has no
 * public endpoint, so this is how to look at it: run "oba-db-check" inside
 * the virtual network, for example as a one-off Container Apps job.
 *
 * The statement is the arguments joined by spaces, or DB_CHECK_SQL, or a
 * query that says who is signed in.
 */
public final class DbCheck {

  private DbCheck() {
  }

  public static void main(String[] args) throws Exception {
    String sql = args.length > 0 ? String.join(" ", args) : System.getenv("DB_CHECK_SQL");
    if (sql == null || sql.trim().isEmpty()) {
      sql = "select current_user, current_database(), now()";
    }

    Properties properties = new Properties();
    properties.setProperty("user", require("JDBC_USER"));
    String password = System.getenv("JDBC_PASSWORD");
    if (password != null && !password.isEmpty()) {
      properties.setProperty("password", password);
    }
    properties.setProperty("loginTimeout", "30");

    try (Connection connection = DriverManager.getConnection(require("JDBC_URL"), properties);
        Statement statement = connection.createStatement()) {
      long remaining = ManagedIdentityAuthenticationPlugin.secondsUntilExpiry();
      if (remaining > 0) {
        System.out.println("DBCHECK token_seconds_left=" + remaining);
      }
      if (!statement.execute(sql)) {
        System.out.println("DBCHECK updated=" + statement.getUpdateCount());
        return;
      }
      try (ResultSet rows = statement.getResultSet()) {
        ResultSetMetaData columns = rows.getMetaData();
        int count = 0;
        while (rows.next()) {
          StringBuilder line = new StringBuilder("DBCHECK row");
          for (int i = 1; i <= columns.getColumnCount(); i++) {
            line.append(' ').append(columns.getColumnLabel(i)).append('=').append(rows.getString(i));
          }
          System.out.println(line);
          count++;
        }
        System.out.println("DBCHECK rows=" + count);
      }
    }
  }

  private static String require(String name) {
    String value = System.getenv(name);
    if (value == null || value.isEmpty()) {
      throw new IllegalStateException(name + " is not set");
    }
    return value;
  }
}
