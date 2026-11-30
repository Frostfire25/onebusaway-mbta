package org.onebusaway.mbta.dbauth;

import java.io.IOException;
import java.util.Properties;

import org.postgresql.plugin.AuthenticationPlugin;
import org.postgresql.plugin.AuthenticationRequestType;
import org.postgresql.util.PSQLException;
import org.postgresql.util.PSQLState;

/**
 * Lets the PostgreSQL JDBC driver sign in to Azure Database for PostgreSQL as
 * the container app's managed identity, with no stored password.
 *
 * The driver asks this class for a password each time it opens a connection.
 * The answer is a short-lived Microsoft Entra access token; see
 * ManagedIdentityToken for where it comes from.
 *
 * Enabled by naming the class in the JDBC URL:
 *   ...?sslmode=require&authenticationPluginClassName=org.onebusaway.mbta.dbauth.ManagedIdentityAuthenticationPlugin
 * with JDBC_USER set to the identity's name and AZURE_CLIENT_ID to its client
 * ID. Without that URL parameter the driver never loads this class.
 *
 * The deployment in this repository now uses Azure SQL Database and
 * SqlServerManagedIdentityToken. This class is kept for a PostgreSQL server;
 * it ran in Azure on 2026-11-30, before the token code moved into
 * ManagedIdentityToken, and has not been run there since.
 */
public final class ManagedIdentityAuthenticationPlugin implements AuthenticationPlugin {

  /** The audience Azure Database for PostgreSQL accepts tokens for. */
  private static final String RESOURCE = "https://ossrdbms-aad.database.windows.net";

  public ManagedIdentityAuthenticationPlugin() {
  }

  /** The driver passes its connection properties; none are needed here. */
  public ManagedIdentityAuthenticationPlugin(Properties connectionProperties) {
  }

  @Override
  public char[] getPassword(AuthenticationRequestType type) throws PSQLException {
    try {
      return ManagedIdentityToken.get(RESOURCE).value.toCharArray();
    } catch (IOException e) {
      throw new PSQLException(
          "Could not get a database access token for the managed identity: " + e.getMessage(),
          PSQLState.CONNECTION_UNABLE_TO_CONNECT, e);
    }
  }
}
