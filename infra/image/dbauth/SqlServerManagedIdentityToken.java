package org.onebusaway.mbta.dbauth;

import java.io.IOException;
import java.util.Date;

import com.microsoft.sqlserver.jdbc.SQLServerAccessTokenCallback;
import com.microsoft.sqlserver.jdbc.SqlAuthenticationToken;

/**
 * Lets the SQL Server JDBC driver sign in to Azure SQL Database as the
 * container app's managed identity, with no stored password.
 *
 * The driver asks this class for a token each time it opens a connection.
 * Enabled by naming the class in the JDBC URL:
 *   ...;accessTokenCallbackClass=org.onebusaway.mbta.dbauth.SqlServerManagedIdentityToken
 * with AZURE_CLIENT_ID set to the identity's client ID and JDBC_USER and
 * JDBC_PASSWORD left empty: the driver refuses a token together with a user
 * name. Without that URL property the driver never loads this class.
 *
 * The identity must exist as a user in the database; see
 * infra/scripts/Initialize-Database.ps1.
 */
public final class SqlServerManagedIdentityToken implements SQLServerAccessTokenCallback {

  /** The audience Azure SQL Database accepts tokens for. */
  private static final String RESOURCE = "https://database.windows.net/";

  public SqlServerManagedIdentityToken() {
  }

  /**
   * The driver passes the audience and sign-in address the server announced.
   * The audience is used when the server gives one, so that this also works
   * in the Azure clouds whose database address differs.
   */
  @Override
  public SqlAuthenticationToken getAccessToken(String spn, String stsurl) {
    String resource = spn != null && spn.startsWith("https://") ? spn : RESOURCE;
    try {
      ManagedIdentityToken token = ManagedIdentityToken.get(resource);
      return new SqlAuthenticationToken(token.value, new Date(token.expiresOnEpochSeconds * 1000L));
    } catch (IOException e) {
      throw new IllegalStateException(
          "Could not get a database access token for the managed identity: " + e.getMessage(), e);
    }
  }
}