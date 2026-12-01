package org.onebusaway.mbta.dbauth;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.ResultSetMetaData;
import java.sql.Statement;
import java.util.Properties;

/**
 * Signs in to the database exactly as the server does (JDBC_URL and, if set,
 * JDBC_USER and JDBC_PASSWORD) and runs one statement. Run "oba-db-check"
 * anywhere the server's settings and identity are present, for example as a
 * Container Apps job; the hourly database check does.
 *
 * The statement is the arguments joined by spaces, or DB_CHECK_SQL, or a
 * query that says who is signed in.
 */
public final class DbCheck {

  private DbCheck() {
  }

  public static void main(String[] args) throws Exception {
    String url = require("JDBC_URL");
    String sql = args.length > 0 ? String.join(" ", args) : System.getenv("DB_CHECK_SQL");
    if (sql == null || sql.trim().isEmpty()) {
      sql = url.startsWith("jdbc:sqlserver:")
          ? "select SUSER_SNAME() as login, USER_NAME() as db_user, DB_NAME() as db, SYSUTCDATETIME() as utc"
          : "select current_user, current_database(), now()";
    }

    // With identity sign-in to SQL Server there is no user name at all.
    Properties properties = new Properties();
    String user = System.getenv("JDBC_USER");
    if (user != null && !user.isEmpty()) {
      properties.setProperty("user", user);
    }
    String password = System.getenv("JDBC_PASSWORD");
    if (password != null && !password.isEmpty()) {
      properties.setProperty("password", password);
    }
    properties.setProperty("loginTimeout", "30");

    try (Connection connection = DriverManager.getConnection(url, properties);
        Statement statement = connection.createStatement()) {
      long remaining = ManagedIdentityToken.secondsUntilExpiry();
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