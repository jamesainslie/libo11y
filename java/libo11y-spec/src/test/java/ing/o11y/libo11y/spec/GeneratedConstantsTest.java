package ing.o11y.libo11y.spec;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.spec.generated.GoPrintRanges;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.spec.generated.SpecTables;
import java.lang.reflect.Field;
import java.lang.reflect.Modifier;
import java.util.List;
import org.junit.jupiter.api.Test;

/** The generated spec classes publish constants a caller cannot change. */
class GeneratedConstantsTest {
    @Test
    void noPublicStaticFieldIsAMutableArray() {
        for (Class<?> type : List.of(Spec.class, SpecTables.class, GoPrintRanges.class)) {
            for (Field field : type.getFields()) {
                if (Modifier.isStatic(field.getModifiers())) {
                    assertFalse(
                            field.getType().isArray(),
                            type.getSimpleName() + "." + field.getName() + " is a public array a caller can change");
                }
            }
        }
    }

    @Test
    void goPrintRangesAnswersLikeGoIsPrint() {
        assertTrue(GoPrintRanges.isPrint(' '));
        assertTrue(GoPrintRanges.isPrint('~'));
        assertTrue(GoPrintRanges.isPrint(0x00E9));
        assertTrue(GoPrintRanges.isPrint(0x1F600));
        assertFalse(GoPrintRanges.isPrint(0x1F));
        assertFalse(GoPrintRanges.isPrint(0x7F));
        assertFalse(GoPrintRanges.isPrint(0x00AD));
        assertFalse(GoPrintRanges.isPrint(-1));
        assertFalse(GoPrintRanges.isPrint(0x110000));
    }
}
