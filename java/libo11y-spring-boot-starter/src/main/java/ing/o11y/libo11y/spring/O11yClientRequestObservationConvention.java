package ing.o11y.libo11y.spring;

import io.micrometer.common.KeyValues;
import io.micrometer.observation.GlobalObservationConvention;
import java.io.IOException;
import java.net.URI;
import org.springframework.http.client.ClientHttpRequest;
import org.springframework.http.client.ClientHttpResponse;
import org.springframework.http.client.observation.ClientRequestObservationContext;
import org.springframework.http.client.observation.ClientRequestObservationConvention;

/**
 * {@link ClientRequestObservationConvention} implementing the libo11y HTTP client semantic
 * convention for {@code RestClient}, {@code RestTemplate}, and {@code @ImportHttpServices}
 * blocking clients.
 */
public final class O11yClientRequestObservationConvention
        implements ClientRequestObservationConvention, GlobalObservationConvention<ClientRequestObservationContext> {
    /** Creates the HTTP client request observation convention. */
    public O11yClientRequestObservationConvention() {}

    @Override
    public String getName() {
        return HttpClientKeyBuilder.METRIC_NAME;
    }

    @Override
    public String getContextualName(ClientRequestObservationContext context) {
        ClientHttpRequest req = context.getCarrier();
        return HttpClientKeyBuilder.contextualName(req != null ? req.getMethod().name() : null);
    }

    @Override
    public KeyValues getLowCardinalityKeyValues(ClientRequestObservationContext context) {
        ClientHttpRequest req = context.getCarrier();
        String method = req != null ? req.getMethod().name() : null;
        URI uri = req != null ? req.getURI() : null;
        int status = readStatus(context.getResponse());
        return HttpClientKeyBuilder.lowCardinality(method, uri, status, context.getError());
    }

    @Override
    public KeyValues getHighCardinalityKeyValues(ClientRequestObservationContext context) {
        ClientHttpRequest req = context.getCarrier();
        String method = req != null ? req.getMethod().name() : null;
        URI uri = req != null ? req.getURI() : null;
        return HttpClientKeyBuilder.highCardinality(method, uri);
    }

    private static int readStatus(@org.jspecify.annotations.Nullable ClientHttpResponse response) {
        if (response == null) {
            return 0;
        }
        try {
            return response.getStatusCode().value();
        } catch (IOException ex) {
            return 0;
        }
    }
}
