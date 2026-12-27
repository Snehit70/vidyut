package android.util

/** The platform class is a stub that throws in JVM tests; this one works. */
object Base64 {
    const val NO_WRAP = 2

    @JvmStatic
    fun encodeToString(input: ByteArray, @Suppress("UNUSED_PARAMETER") flags: Int): String =
        java.util.Base64.getEncoder().encodeToString(input)
}
