package ing.o11y.libo11y.spring;

import jakarta.servlet.ServletRequestEvent;
import jakarta.servlet.ServletRequestListener;
import jakarta.servlet.http.HttpServletRequest;
import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** Waits for Tomcat to finish a request and its dispatches after the client reads the body. */
final class TomcatRequestCompletion implements ServletRequestListener {
    private static final String REQUEST_ID_HEADER = "X-Libo11y-Test-Request";
    private final Map<String, CountDownLatch> pending = new ConcurrentHashMap<>();

    HttpResponse<String> send(HttpClient client, HttpRequest.Builder builder) throws IOException, InterruptedException {
        String id = UUID.randomUUID().toString();
        HttpRequest request = builder.header(REQUEST_ID_HEADER, id)
                .timeout(Duration.ofSeconds(5))
                .build();
        CountDownLatch complete = new CountDownLatch(1);
        pending.put(id, complete);
        try {
            HttpResponse<String> response = client.send(request, HttpResponse.BodyHandlers.ofString());
            awaitCompletion(complete, request.uri());
            return response;
        } catch (IOException clientFailure) {
            // A committed response can abort while Tomcat is still unwinding its filters.
            try {
                awaitCompletion(complete, request.uri());
            } catch (AssertionError timeout) {
                timeout.addSuppressed(clientFailure);
                throw timeout;
            }
            throw clientFailure;
        } finally {
            pending.remove(id);
        }
    }

    private static void awaitCompletion(CountDownLatch complete, URI uri) throws InterruptedException {
        if (!complete.await(5, TimeUnit.SECONDS)) {
            throw new AssertionError("Tomcat did not finish the request: " + uri);
        }
    }

    @Override
    public void requestDestroyed(ServletRequestEvent event) {
        if (event.getServletRequest() instanceof HttpServletRequest request) {
            String id = request.getHeader(REQUEST_ID_HEADER);
            CountDownLatch complete = id == null ? null : pending.remove(id);
            if (complete != null) {
                complete.countDown();
            }
        }
    }
}
