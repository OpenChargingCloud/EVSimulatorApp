package cloud.charging.v2g.exi

import java.math.BigInteger
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith

/**
 * `xs:integer`, which has no largest value.
 *
 * Until 2026-12-29 it was read as an `xs:long`. ISO 15118 uses it for the serial number of a certificate,
 * and real ones have up to 160 bits, so a car could not have named most V2G roots.
 */
class ExiIntegerTest {

    private fun encoded(write: (BitWriter) -> Unit): ByteArray {
        val buffer = ByteArray(64)
        val w = BitWriter(buffer)
        write(w)
        w.alignToByte()
        return buffer.copyOf(w.bytesWritten)
    }

    @Test
    fun `within 64 bits it has the bits of a signed integer`() {
        for (value in listOf(0L, 1L, -1L, 127L, 128L, -128L, -129L, Long.MAX_VALUE, Long.MIN_VALUE))
            assertContentEquals(encoded { ExiPrimitives.writeSignedInteger(it, value) },
                                encoded { ExiPrimitives.writeInteger(it, BigInteger.valueOf(value)) }, "$value")
    }

    /** 128 bits, and the 160 that RFC 5280 allows the serial number of a certificate. */
    @Test
    fun `beyond 64 bits it round-trips`() {
        for (text in listOf("170141183460469231731687303715884105728", "-170141183460469231731687303715884105728",
                            "1461501637330902918203684832716283019655932542975")) {
            val value = BigInteger(text)
            val bytes = encoded { ExiPrimitives.writeInteger(it, value) }
            assertEquals(value, ExiPrimitives.readInteger(BitReader(bytes)))
            assertEquals(value, JsonPrimitives.integer(JsonString(text), "x509SerialNumber", "X509IssuerSerialType"))
            assertEquals(text,  JsonPrimitives.fromInteger(value))
        }
    }

    @Test
    fun `one that does not end is refused`() {
        assertFailsWith<IllegalArgumentException> {
            ExiPrimitives.readInteger(BitReader(ByteArray(200) { 0xFF.toByte() }))
        }
    }
}
