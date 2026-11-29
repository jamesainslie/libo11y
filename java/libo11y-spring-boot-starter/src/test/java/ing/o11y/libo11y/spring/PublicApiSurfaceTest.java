package ing.o11y.libo11y.spring;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

import ing.o11y.libo11y.O11y;
import ing.o11y.libo11y.micrometer.SensitivityMeterFilter;
import ing.o11y.libo11y.spec.generated.Spec;
import ing.o11y.libo11y.test.O11yRecorder;
import java.io.IOException;
import java.io.InputStream;
import java.io.UncheckedIOException;
import java.lang.reflect.Constructor;
import java.lang.reflect.Executable;
import java.lang.reflect.Field;
import java.lang.reflect.GenericArrayType;
import java.lang.reflect.Method;
import java.lang.reflect.Modifier;
import java.lang.reflect.ParameterizedType;
import java.lang.reflect.RecordComponent;
import java.lang.reflect.Type;
import java.lang.reflect.TypeVariable;
import java.lang.reflect.WildcardType;
import java.net.URISyntaxException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Collections;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Set;
import java.util.TreeSet;
import java.util.jar.JarEntry;
import java.util.jar.JarInputStream;
import java.util.stream.Stream;
import org.junit.jupiter.api.Test;

/**
 * No public or protected signature outside an {@code internal} package names a type from one, or a
 * libo11y type a caller cannot see because it, or a type enclosing it, is not public.
 * It reads the compiled classes of every module whose classes can see {@code internal}: the core,
 * the test module, the Micrometer bridge and this starter. The spec module and the CLI cannot
 * depend on the core, so they have no {@code internal} type to leak.
 */
class PublicApiSurfaceTest {

    /** One class from each module, to find that module's compiled classes. */
    private static final List<Class<?>> MODULE_ANCHORS = List.of(
            Spec.class, O11y.class, O11yRecorder.class, SensitivityMeterFilter.class, O11yAutoConfiguration.class);

    @Test
    void noPublicSignatureOutsideInternalNamesAHiddenType() {
        Set<String> leaks = new TreeSet<>();
        int checked = 0;
        for (Class<?> anchor : MODULE_ANCHORS) {
            for (String name : classNames(anchor)) {
                if (isInternal(name)) {
                    continue;
                }
                Class<?> type = load(name, anchor.getClassLoader());
                if (!isExported(type)) {
                    continue;
                }
                checked++;
                checkType(type, leaks);
            }
        }
        int total = checked;
        assertTrue(total > 50, () -> "only " + total + " public classes were found to check");
        assertEquals(Set.of(), leaks, "public signatures that name an internal or non-public type");
    }

    @Test
    void theCheckSeesALeak() {
        Set<String> leaks = new TreeSet<>();
        checkType(Leaky.class, leaks);
        assertEquals(
                Set.of(
                        "ing.o11y.libo11y.spring.PublicApiSurfaceTest$Leaky field FIELD",
                        "ing.o11y.libo11y.spring.PublicApiSurfaceTest$Leaky method returns()",
                        "ing.o11y.libo11y.spring.PublicApiSurfaceTest$Leaky method generic(java.util.List)",
                        "ing.o11y.libo11y.spring.PublicApiSurfaceTest$Leaky method bounded()",
                        "ing.o11y.libo11y.spring.PublicApiSurfaceTest$Leaky method packagePrivateType()"),
                leaks);
    }

    /** A public class whose public members each name an internal type in a different place. */
    public static class Leaky {
        /** A field. */
        public static final ing.o11y.libo11y.internal.InstanceId FIELD = null;

        /** Not checked: private. */
        private ing.o11y.libo11y.internal.InstanceId hidden() {
            return null;
        }

        /**
         * A return type.
         *
         * @return nothing
         */
        public ing.o11y.libo11y.internal.InstanceId returns() {
            return hidden();
        }

        /**
         * A type argument of a parameter.
         *
         * @param ids ignored
         */
        public void generic(List<? extends ing.o11y.libo11y.internal.InstanceId> ids) {}

        /**
         * A type variable bound.
         *
         * @param <T> the bound type
         * @return nothing
         */
        @SuppressWarnings("TypeParameterUnusedInFormals") // the bound is what the check must find
        public <T extends ing.o11y.libo11y.internal.InstanceId> T bounded() {
            return null;
        }

        /**
         * A package-private return type.
         *
         * @return nothing
         */
        public PackagePrivate packagePrivateType() {
            return new PackagePrivate();
        }
    }

    /** A libo11y type no caller outside this package can name. */
    static final class PackagePrivate {}

    private static void checkType(Class<?> type, Set<String> leaks) {
        String owner = type.getName();
        check(owner + " superclass", type.getGenericSuperclass(), leaks);
        for (Type iface : type.getGenericInterfaces()) {
            check(owner + " interface", iface, leaks);
        }
        for (TypeVariable<?> tv : type.getTypeParameters()) {
            check(owner + " type parameter " + tv.getName(), tv, leaks);
        }
        if (type.isRecord()) {
            for (RecordComponent rc : type.getRecordComponents()) {
                check(owner + " record component " + rc.getName(), rc.getGenericType(), leaks);
            }
        }
        for (Field f : type.getDeclaredFields()) {
            if (visible(type, f.getModifiers()) && !f.isSynthetic()) {
                check(owner + " field " + f.getName(), f.getGenericType(), leaks);
            }
        }
        for (Constructor<?> c : type.getDeclaredConstructors()) {
            if (visible(type, c.getModifiers()) && !c.isSynthetic()) {
                checkExecutable(owner + " constructor" + params(c), c, leaks);
            }
        }
        for (Method m : type.getDeclaredMethods()) {
            if (visible(type, m.getModifiers()) && !m.isSynthetic() && !m.isBridge()) {
                String where = owner + " method " + m.getName() + params(m);
                checkExecutable(where, m, leaks);
                check(where, m.getGenericReturnType(), leaks);
            }
        }
    }

    private static void checkExecutable(String where, Executable e, Set<String> leaks) {
        for (Type p : e.getGenericParameterTypes()) {
            check(where, p, leaks);
        }
        for (Type t : e.getGenericExceptionTypes()) {
            check(where, t, leaks);
        }
        for (TypeVariable<?> tv : e.getTypeParameters()) {
            check(where, tv, leaks);
        }
    }

    private static String params(Executable e) {
        List<String> names = new ArrayList<>();
        for (Class<?> p : e.getParameterTypes()) {
            names.add(p.getName());
        }
        return "(" + String.join(", ", names) + ")";
    }

    private static void check(String where, Type type, Set<String> leaks) {
        if (type != null && mentionsHidden(type, Collections.newSetFromMap(new IdentityHashMap<>()))) {
            leaks.add(where);
        }
    }

    /** Reports whether {@code type} names an internal libo11y type, or one a caller cannot see. */
    private static boolean mentionsHidden(Type type, Set<Type> seen) {
        if (!seen.add(type)) {
            return false;
        }
        if (type instanceof Class<?> c) {
            Class<?> base = c;
            while (base.isArray()) {
                base = base.getComponentType();
            }
            return !base.isPrimitive() && isHidden(base);
        }
        if (type instanceof ParameterizedType p) {
            if (mentionsHidden(p.getRawType(), seen)
                    || (p.getOwnerType() != null && mentionsHidden(p.getOwnerType(), seen))) {
                return true;
            }
            for (Type arg : p.getActualTypeArguments()) {
                if (mentionsHidden(arg, seen)) {
                    return true;
                }
            }
            return false;
        }
        if (type instanceof WildcardType w) {
            return Stream.concat(Stream.of(w.getUpperBounds()), Stream.of(w.getLowerBounds()))
                    .anyMatch(b -> mentionsHidden(b, seen));
        }
        if (type instanceof TypeVariable<?> tv) {
            return Stream.of(tv.getBounds()).anyMatch(b -> mentionsHidden(b, seen));
        }
        if (type instanceof GenericArrayType g) {
            return mentionsHidden(g.getGenericComponentType(), seen);
        }
        return false;
    }

    private static boolean isHidden(Class<?> type) {
        return type.getName().startsWith("ing.o11y.") && (isInternal(type.getName()) || !isExported(type));
    }

    /** A member a caller outside the package can use: public, or protected on a subclassable type. */
    private static boolean visible(Class<?> owner, int modifiers) {
        return Modifier.isPublic(modifiers)
                || (Modifier.isProtected(modifiers) && !Modifier.isFinal(owner.getModifiers()));
    }

    /** A type a caller outside the package can name: public, and every enclosing type public too. */
    private static boolean isExported(Class<?> type) {
        for (Class<?> t = type; t != null; t = t.getEnclosingClass()) {
            if (!Modifier.isPublic(t.getModifiers()) || t.isAnonymousClass() || t.isLocalClass()) {
                return false;
            }
        }
        return true;
    }

    private static boolean isInternal(String className) {
        return className.contains(".internal.");
    }

    private static Class<?> load(String name, ClassLoader loader) {
        try {
            return Class.forName(name, false, loader);
        } catch (ClassNotFoundException ex) {
            throw new IllegalStateException(name, ex);
        }
    }

    /** Every class name in the directory or jar that holds {@code anchor}. */
    private static List<String> classNames(Class<?> anchor) {
        Path root;
        try {
            root = Path.of(
                    anchor.getProtectionDomain().getCodeSource().getLocation().toURI());
        } catch (URISyntaxException ex) {
            throw new IllegalStateException(ex);
        }
        List<String> names = new ArrayList<>();
        try {
            if (Files.isDirectory(root)) {
                try (Stream<Path> files = Files.walk(root)) {
                    files.map(root::relativize)
                            .map(Path::toString)
                            .filter(f -> f.endsWith(".class") && !f.endsWith("package-info.class"))
                            .forEach(f -> names.add(
                                    toClassName(f.replace(root.getFileSystem().getSeparator(), "/"))));
                }
            } else {
                try (InputStream in = Files.newInputStream(root);
                        JarInputStream jar = new JarInputStream(in)) {
                    for (JarEntry e = jar.getNextJarEntry(); e != null; e = jar.getNextJarEntry()) {
                        String f = e.getName();
                        if (f.endsWith(".class") && !f.endsWith("package-info.class") && !f.startsWith("META-INF/")) {
                            names.add(toClassName(f));
                        }
                    }
                }
            }
        } catch (IOException ex) {
            throw new UncheckedIOException(ex);
        }
        return names;
    }

    private static String toClassName(String path) {
        return path.substring(0, path.length() - ".class".length()).replace('/', '.');
    }
}
