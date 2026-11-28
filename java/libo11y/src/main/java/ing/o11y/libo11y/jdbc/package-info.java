/**
 * JDBC instrumentation: {@link ing.o11y.libo11y.jdbc.O11yDataSource} wraps a {@link
 * javax.sql.DataSource} with a {@code CLIENT} span and the {@code db.client.operation.duration}
 * histogram per statement, and {@link ing.o11y.libo11y.jdbc.SqlSanitizer} removes every literal
 * from a statement before it becomes {@code db.query.text}.
 */
@NullMarked
package ing.o11y.libo11y.jdbc;

import org.jspecify.annotations.NullMarked;
