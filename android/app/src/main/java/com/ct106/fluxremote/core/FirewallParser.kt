package com.ct106.flux_remote.core

import com.ct106.flux_remote.model.FirewallRule

/** Client-side rule validation; mirrors flux-monitor src/lib/firewall.ts. */
object FirewallParser {
    const val MAX_RULES = 256
    const val MAX_SOURCES_PER_RULE = 128
    const val MAX_PORTS_LENGTH = 2048
    const val MAX_DESCRIPTION_LENGTH = 120

    sealed class Result<out T> {
        data class Ok<T>(val value: T) : Result<T>()
        data class Err(val code: String) : Result<Nothing>()
    }

    private val portPart = Regex("^([0-9]{1,5})(?:-([0-9]{1,5}))?$")
    private val plainNumber = Regex("^(?:0|[1-9][0-9]*)$")
    private val hextet = Regex("^[0-9a-fA-F]{1,4}$")
    private val cidrChars = Regex("^[a-fA-F0-9:./]+$")

    fun parsePorts(input: String): Result<String> {
        val text = input.replace('，', ',').trim()
        if (text == "*") return Result.Ok("*")
        if (text.isEmpty() || text.length > MAX_PORTS_LENGTH) return Result.Err("port")

        val spans = mutableListOf<IntArray>()
        for (part in text.split(",")) {
            val match = portPart.matchEntire(part.trim()) ?: return Result.Err("port")
            val low = match.groupValues[1].toInt()
            val high = match.groupValues[2].ifEmpty { match.groupValues[1] }.toInt()
            if (low < 1 || high > 65535 || low > high) return Result.Err("port")
            spans.add(intArrayOf(low, high))
        }
        spans.sortWith(compareBy<IntArray> { it[0] }.thenBy { it[1] })
        val merged = mutableListOf<IntArray>()
        for (span in spans) {
            val last = merged.lastOrNull()
            if (last != null && span[0] <= last[1] + 1) last[1] = maxOf(last[1], span[1])
            else merged.add(span.copyOf())
        }
        if (merged.size == 1 && merged[0][0] == 1 && merged[0][1] == 65535) return Result.Ok("*")
        return Result.Ok(merged.joinToString(",") { if (it[0] == it[1]) "${it[0]}" else "${it[0]}-${it[1]}" })
    }

    fun parseSources(text: String): Result<List<String>> {
        val tokens = text.trim().split(Regex("[\\s,，]+")).filter { it.isNotEmpty() }
        if (tokens.isEmpty()) return Result.Err("sources")
        if (tokens.size == 1 && tokens[0].lowercase() == "any") return Result.Ok(listOf("any"))
        if (tokens.size > MAX_SOURCES_PER_RULE) return Result.Err("sources")

        val byCanonical = linkedMapOf<String, Cidr>()
        for (token in tokens) {
            val cidr = parseCidr(token) ?: return Result.Err("source_address")
            byCanonical[cidr.canonical] = cidr
        }
        return Result.Ok(byCanonical.values.sorted().map { it.canonical })
    }

    fun parseRule(
        enabled: Boolean,
        action: String,
        proto: String,
        sourcesText: String,
        portsText: String,
        description: String
    ): Result<FirewallRule> {
        if (action !in setOf("allow", "deny") ||
            proto !in setOf("tcp", "udp", "tcp/udp") ||
            description.length > MAX_DESCRIPTION_LENGTH
        ) return Result.Err("rule")
        val sources = when (val r = parseSources(sourcesText)) {
            is Result.Ok -> r.value
            is Result.Err -> return r
        }
        val ports = when (val r = parsePorts(portsText)) {
            is Result.Ok -> r.value
            is Result.Err -> return r
        }
        return Result.Ok(FirewallRule(enabled, action, proto, sources, ports, description))
    }

    class Cidr(val isV6: Boolean, val words: List<Long>, val prefix: Int) : Comparable<Cidr> {
        val canonical: String
            get() = if (isV6) "${formatV6(words.map { it.toInt() })}/$prefix" else "${formatV4(words[0])}/$prefix"

        override fun compareTo(other: Cidr): Int {
            if (isV6 != other.isV6) return if (isV6) 1 else -1
            for (i in words.indices) {
                if (words[i] != other.words[i]) return words[i].compareTo(other.words[i])
            }
            return prefix.compareTo(other.prefix)
        }
    }

    /** Strict CIDR: host bits must be zero; IPv4 octets without leading zeros. */
    fun parseCidr(text: String): Cidr? {
        if (!cidrChars.matches(text)) return null
        val parts = text.split("/")
        if (parts.size > 2) return null
        val prefixText = parts.getOrNull(1)

        if (parts[0].contains(':')) {
            val groups = parseV6(parts[0]) ?: return null
            var prefix = 128
            if (prefixText != null) {
                if (prefixText.length !in 1..3 || !plainNumber.matches(prefixText)) return null
                prefix = prefixText.toInt()
                if (prefix > 128) return null
                val full = prefix / 16
                val rem = prefix % 16
                if (rem > 0 && (groups[full] and ((1 shl (16 - rem)) - 1)) != 0) return null
                for (i in (full + if (rem > 0) 1 else 0) until 8) if (groups[i] != 0) return null
            }
            return Cidr(true, groups.map { it.toLong() }, prefix)
        }

        val value = parseV4(parts[0]) ?: return null
        var prefix = 32
        if (prefixText != null) {
            if (prefixText.length !in 1..2 || !plainNumber.matches(prefixText)) return null
            prefix = prefixText.toInt()
            if (prefix > 32) return null
            val mask = if (prefix == 0) 0L else (0xffffffffL shl (32 - prefix)) and 0xffffffffL
            if (value and mask.inv() and 0xffffffffL != 0L) return null
        }
        return Cidr(false, listOf(value), prefix)
    }

    private fun parseV4(text: String): Long? {
        val parts = text.split(".")
        if (parts.size != 4) return null
        var acc = 0L
        for (part in parts) {
            if (part.length !in 1..3 || !plainNumber.matches(part)) return null
            val octet = part.toInt()
            if (octet > 255) return null
            acc = (acc shl 8) or octet.toLong()
        }
        return acc
    }

    private fun parseHextets(tokens: List<String>, allowEmbeddedV4: Boolean): List<Int>? {
        val groups = mutableListOf<Int>()
        tokens.forEachIndexed { i, token ->
            if (token.contains('.')) {
                if (!allowEmbeddedV4 || i != tokens.size - 1) return null
                val v4 = parseV4(token) ?: return null
                groups.add(((v4 shr 16) and 0xffff).toInt())
                groups.add((v4 and 0xffff).toInt())
            } else {
                if (!hextet.matches(token)) return null
                groups.add(token.toInt(16))
            }
        }
        return groups
    }

    private fun parseV6(text: String): List<Int>? {
        if (!text.contains(':') || text.contains(":::")) return null
        if ((text.startsWith(":") && !text.startsWith("::")) || (text.endsWith(":") && !text.endsWith("::"))) return null
        val halves = text.split("::")
        if (halves.size > 2) return null
        val compressed = halves.size == 2
        val leftTokens = if (halves[0].isEmpty()) emptyList() else halves[0].split(":")
        val rightTokens = if (compressed && halves[1].isNotEmpty()) halves[1].split(":") else emptyList()
        val left = parseHextets(leftTokens, !compressed) ?: return null
        val right = parseHextets(rightTokens, compressed) ?: return null
        if (compressed) {
            val missing = 8 - (left.size + right.size)
            if (missing < 1) return null
            return left + List(missing) { 0 } + right
        }
        return if (left.size == 8) left else null
    }

    private fun formatV4(value: Long): String =
        "${(value shr 24) and 0xff}.${(value shr 16) and 0xff}.${(value shr 8) and 0xff}.${value and 0xff}"

    private fun formatV6(groups: List<Int>): String {
        var bestStart = -1
        var bestLen = 0
        var curStart = -1
        var curLen = 0
        for (i in 0 until 8) {
            if (groups[i] == 0) {
                if (curStart == -1) { curStart = i; curLen = 1 } else curLen++
                if (curLen > bestLen) { bestStart = curStart; bestLen = curLen }
            } else {
                curStart = -1; curLen = 0
            }
        }
        fun hex(list: List<Int>) = list.joinToString(":") { it.toString(16) }
        if (bestLen < 2) return hex(groups)
        return "${hex(groups.subList(0, bestStart))}::${hex(groups.subList(bestStart + bestLen, 8))}"
    }
}
