package ing.o11y.libo11y.spring;

import io.micrometer.common.KeyValues;
import io.micrometer.observation.GlobalObservationConvention;
import java.net.URI;
import org.springframework.web.reactive.function.client.ClientRequest;
import org.springframework.web.reactive.function.client.ClientRequestObservationContext;
import org.springframework.web.reactive.function.client.ClientRequestObservationConvention;
import org.springframework.web.reactive.function.client.ClientResponse;

/**
 * {@link ClientRequestObservationConvention} implementing the libo11y HTTP client semantic
 * convention for reactive {@code WebClient} requests.
 */
public final class O11yWebClientRequestObservationConvention
        implements ClientRequestObservationConvention, GlobalObservationConvention<ClientRequestObservationContext> {
    /** Creates the WebClient request observation convention. */
    public O11yWebClientRequestObservationConvention() {}

    @Override
    public String getName() {
        return HttpClientKeyBuilder.METRIC_NAME;
    }

    @Override
    public String getContextualName(ClientRequestObservationContext context) {
        ClientRequest req = context.getRequest();
        return HttpClientKeyBuilder.contextualName(req != null ? req.method().name() : null);
    }

    @Override
    public KeyValues getLowCardinalityKeyValues(ClientRequestObservationContext context) {
        ClientRequest req = context.getRequest();
        String method = req != null ? req.method().name() : null;
        URI uri = req != null ? req.url() : null;
        ClientResponse res = context.getResponse();
        int status = res != null ? res.statusCode().value() : 0;
        return HttpClientKeyBuilder.lowCardinality(method, uri, status, context.getError());
    }

    @Override
    public KeyValues getHighCardinalityKeyValues(ClientRequestObservationContext context) {
        ClientRequest req = context.getRequest();
        String method = req != null ? req.method().name() : null;
        URI uri = req != null ? req.url() : null;
        return HttpClientKeyBuilder.highCardinality(method, uri);
    }
}
