package org.onebusaway.mbta.dbauth;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.Properties;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import org.postgresql.plugin.AuthenticationPlugin;
import org.postgresql.plugin.AuthenticationRequestType;
import org.postgresql.util.PSQLException;
import org.postgresql.util.PSQLState;

/**
 * Lets the PostgreSQL JDBC driver sign in to Azure Database for PostgreSQL as
 * the container app's managed identity, with no stored password.
 *
 * The driver asks this class for a password each time it opens a connection.
 * The answer is a short-lived Microsoft Entra access token, fetched from the
 * identity endpoint that Azure Container Apps exposes inside the container.
 *
 * Enabled by naming the class in the JDBC URL:
 *   ...?sslmode=require&authenticationPluginClassName=org.onebusaway.mbta.dbauth.ManagedIdentityAuthenticationPlugin
 * with JDBC_USER set to the identity's name and AZURE_CLIENT_ID to its client
 * ID. Without that URL parameter the driver never loads this class.
 *
 * It uses only the JDK, on purpose: Microsoft's own plugin brings some forty
 * libraries that would share a class loader with the old Jackson and Gson
 * versions OneBusAway ships.
 */
public final class ManagedIdentityAuthenticationPlugin implements AuthenticationPlugin {

  /** The audience Azure Database for PostgreSQL accepts tokens for. */
  private static final String RESOURCE = "https://ossrdbms-aad.database.windows.net";

  /** A cached token is reused only while it has at least this long left. */
  private static final long MIN_REMAINING_SECONDS = 600;

  private static final int ATTEMPTS = 3;

  private static final Pattern ACCESS_TOKEN = Pattern.compile("\"access_token\"\\s*:\\s*\"([^\"]+)\"");
  private static final Pattern EXPIRES_ON = Pattern.compile("\"expires_on\"\\s*:\\s*\"?(\\d+)\"?");

  private static final Object LOCK = new Object();
  private static String cachedToken;
  private static long cachedExpiresOnEpochSeconds;

  public ManagedIdentityAuthenticationPlugin() {
  }

  /** The driver passes its connection properties; none are needed here. */
  public ManagedIdentityAuthenticationPlugin(Properties connectionProperties) {
  }

  @Override
  public char[] getPassword(AuthenticationRequestType type) throws PSQLException {
    try {
      return currentToken().toCharArray();
    } catch (IOException e) {
      throw new PSQLException(
          "Could not get a database access token for the managed identity: " + e.getMessage(),
          PSQLState.CONNECTION_UNABLE_TO_CONNECT, e);
    }
  }

  /** Seconds until the token last handed out expires; for diagnostics only. */
  public static long secondsUntilExpiry() {
    synchronized (LOCK) {
      return cachedToken == null ? 0 : cachedExpiresOnEpochSeconds - nowEpochSeconds();
    }
  }

  private static String currentToken() throws IOException {
    synchronized (LOCK) {
      if (cachedToken != null && cachedExpiresOnEpochSeconds - nowEpochSeconds() >= MIN_REMAINING_SECONDS) {
        return cachedToken;
      }
      IOException last = null;
      for (int attempt = 1; attempt <= ATTEMPTS; attempt++) {
        try {
          fetch();
          return cachedToken;
        } catch (IOException e) {
          last = e;
          if (attempt < ATTEMPTS) {
            try {
              Thread.sleep(500L * attempt);
            } catch (InterruptedException interrupted) {
              Thread.currentThread().interrupt();
              break;
            }
          }
        }
      }
      // A token that has not actually expired is still better than none.
      if (cachedToken != null && cachedExpiresOnEpochSeconds - nowEpochSeconds() > 30) {
        return cachedToken;
      }
      System.out.println("oba-dbauth: ERROR could not get a database access token: " + last.getMessage());
      throw last;
    }
  }

  private static void fetch() throws IOException {
    String endpoint = System.getenv("IDENTITY_ENDPOINT");
    String header = System.getenv("IDENTITY_HEADER");
    if (isBlank(endpoint) || isBlank(header)) {
      throw new IOException("IDENTITY_ENDPOINT and IDENTITY_HEADER are not set; "
          + "this container has no managed identity assigned");
    }
    StringBuilder url = new StringBuilder(endpoint)
        .append(endpoint.contains("?") ? '&' : '?')
        .append("api-version=2019-08-01&resource=")
        .append(URLEncoder.encode(RESOURCE, "UTF-8"));
    // Needed for a user-assigned identity; without it Azure assumes the
    // system-assigned one.
    String clientId = System.getenv("AZURE_CLIENT_ID");
    if (!isBlank(clientId)) {
      url.append("&client_id=").append(URLEncoder.encode(clientId.trim(), "UTF-8"));
    }

    HttpURLConnection connection = (HttpURLConnection) new URL(url.toString()).openConnection();
    try {
      connection.setConnectTimeout(5000);
      connection.setReadTimeout(15000);
      connection.setRequestProperty("X-IDENTITY-HEADER", header);
      int status = connection.getResponseCode();
      InputStream stream = status >= 400 ? connection.getErrorStream() : connection.getInputStream();
      String body = stream == null ? "" : read(stream);
      if (status != 200) {
        // An error body describes the failure and carries no token.
        throw new IOException("the identity endpoint answered HTTP " + status + ": " + abbreviate(body));
      }
      Matcher token = ACCESS_TOKEN.matcher(body);
      if (!token.find()) {
        throw new IOException("the identity endpoint's answer had no access_token");
      }
      Matcher expires = EXPIRES_ON.matcher(body);
      cachedToken = token.group(1);
      // With no expiry given the token is never reused.
      cachedExpiresOnEpochSeconds = expires.find() ? Long.parseLong(expires.group(1)) : 0;
      // Shows up in the container's console log, so that renewals (about once
      // a day, when a connection is next opened) can be seen to happen.
      System.out.println("oba-dbauth: fetched a database access token for the managed identity, valid for "
          + (cachedExpiresOnEpochSeconds - nowEpochSeconds()) + " s");
    } finally {
      connection.disconnect();
    }
  }

  private static String read(InputStream stream) throws IOException {
    try (InputStream in = stream) {
      ByteArrayOutputStream out = new ByteArrayOutputStream();
      byte[] buffer = new byte[4096];
      int n;
      while ((n = in.read(buffer)) > 0) {
        out.write(buffer, 0, n);
      }
      return new String(out.toByteArray(), StandardCharsets.UTF_8);
    }
  }

  private static long nowEpochSeconds() {
    return System.currentTimeMillis() / 1000;
  }

  private static boolean isBlank(String value) {
    return value == null || value.trim().isEmpty();
  }

  private static String abbreviate(String text) {
    String oneLine = text.replaceAll("\\s+", " ").trim();
    return oneLine.length() <= 300 ? oneLine : oneLine.substring(0, 300) + "...";
  }
}
