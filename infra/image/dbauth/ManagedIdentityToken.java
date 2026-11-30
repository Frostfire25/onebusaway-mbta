package org.onebusaway.mbta.dbauth;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Fetches Microsoft Entra access tokens for the container app's managed
 * identity from the identity endpoint that Azure Container Apps exposes inside
 * the container (IDENTITY_ENDPOINT and IDENTITY_HEADER). AZURE_CLIENT_ID names
 * the identity when it is a user-assigned one.
 *
 * A token is kept and reused until it has less than ten minutes left, then
 * the endpoint is asked again. The JDBC drivers ask for a token each time
 * they open a connection, so a renewal happens whenever the first connection
 * is opened after that point; connections already open are not affected.
 *
 * It uses only the JDK, on purpose: Microsoft's own libraries for this bring
 * some forty jars that would share a class loader with the old Jackson and
 * Gson versions OneBusAway ships.
 */
final class ManagedIdentityToken {

  /** A cached token is reused only while it has at least this long left. */
  private static final long MIN_REMAINING_SECONDS = 600;

  private static final int ATTEMPTS = 3;

  private static final Pattern ACCESS_TOKEN = Pattern.compile("\"access_token\"\\s*:\\s*\"([^\"]+)\"");
  private static final Pattern EXPIRES_ON = Pattern.compile("\"expires_on\"\\s*:\\s*\"?(\\d+)\"?");

  private static final Object LOCK = new Object();
  private static final Map<String, ManagedIdentityToken> CACHE = new HashMap<String, ManagedIdentityToken>();

  final String value;
  final long expiresOnEpochSeconds;

  private ManagedIdentityToken(String value, long expiresOnEpochSeconds) {
    this.value = value;
    this.expiresOnEpochSeconds = expiresOnEpochSeconds;
  }

  /**
   * A token for the given audience, for example
   * "https://database.windows.net/" for Azure SQL.
   */
  static ManagedIdentityToken get(String resource) throws IOException {
    synchronized (LOCK) {
      ManagedIdentityToken cached = CACHE.get(resource);
      if (cached != null && cached.secondsLeft() >= MIN_REMAINING_SECONDS) {
        return cached;
      }
      IOException last = null;
      for (int attempt = 1; attempt <= ATTEMPTS; attempt++) {
        try {
          ManagedIdentityToken fresh = fetch(resource);
          CACHE.put(resource, fresh);
          // Shows up in the container's console log, so that renewals (about
          // once a day, when a connection is next opened) can be seen to happen.
          System.out.println("oba-dbauth: fetched a database access token for the managed identity, valid for "
              + fresh.secondsLeft() + " s"
              + (cached == null ? " (first one in this process)" : " (renewal; the previous one had " + cached.secondsLeft() + " s left)"));
          return fresh;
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
      if (cached != null && cached.secondsLeft() > 30) {
        System.out.println("oba-dbauth: WARNING could not renew the database access token, using the current one for "
            + cached.secondsLeft() + " s more: " + last.getMessage());
        return cached;
      }
      // The alert rule in infra/modules/app.bicep looks for this line.
      System.out.println("oba-dbauth: ERROR could not get a database access token: " + last.getMessage());
      throw last;
    }
  }

  /** Seconds until the token last handed out expires; 0 if none was. For diagnostics only. */
  static long secondsUntilExpiry() {
    synchronized (LOCK) {
      long most = 0;
      for (ManagedIdentityToken token : CACHE.values()) {
        most = Math.max(most, token.secondsLeft());
      }
      return most;
    }
  }

  private long secondsLeft() {
    return expiresOnEpochSeconds - System.currentTimeMillis() / 1000;
  }

  private static ManagedIdentityToken fetch(String resource) throws IOException {
    String endpoint = System.getenv("IDENTITY_ENDPOINT");
    String header = System.getenv("IDENTITY_HEADER");
    if (isBlank(endpoint) || isBlank(header)) {
      throw new IOException("IDENTITY_ENDPOINT and IDENTITY_HEADER are not set; "
          + "this container has no managed identity assigned");
    }
    StringBuilder url = new StringBuilder(endpoint)
        .append(endpoint.contains("?") ? '&' : '?')
        .append("api-version=2019-08-01&resource=")
        .append(URLEncoder.encode(resource, "UTF-8"));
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
      // With no expiry given the token is never reused.
      return new ManagedIdentityToken(token.group(1), expires.find() ? Long.parseLong(expires.group(1)) : 0);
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

  private static boolean isBlank(String value) {
    return value == null || value.trim().isEmpty();
  }

  private static String abbreviate(String text) {
    String oneLine = text.replaceAll("\\s+", " ").trim();
    return oneLine.length() <= 300 ? oneLine : oneLine.substring(0, 300) + "...";
  }
}