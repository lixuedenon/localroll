// apps/mobile/android/app/src/main/kotlin/io/github/lixuedenon/localroll_mobile/PhoneExtras.kt
package io.github.lixuedenon.localroll_mobile

import android.Manifest
import android.content.ContentProviderOperation
import android.content.ContentUris
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.provider.CalendarContract
import android.provider.CalendarContract.Calendars
import android.provider.CalendarContract.Events
import android.provider.ContactsContract
import android.provider.ContactsContract.CommonDataKinds as Kinds
import android.provider.DocumentsContract
import android.provider.Settings
import android.util.Base64
import androidx.activity.result.contract.ActivityResultContracts
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.Executors

/**
 * Contacts, calendar and chosen folders, for moving to another phone and
 * whole backups (beta.252; see lib/services/phone_extras.dart, the entries
 * are described in packages/core phone_pack.dart; the iPhone's part is in
 * AppDelegate.swift). Android has no reminders of its own. What is added
 * stays on this phone: no account, so nothing goes to anybody's servers
 * (contacts: unless the phone itself refuses that).
 * Channel: localroll/extras.
 */
class PhoneExtras(private val activity: FlutterFragmentActivity) {
    private val work = Executors.newSingleThreadExecutor()
    private val cr get() = activity.contentResolver
    private var asked: MethodChannel.Result? = null
    private var picking: MethodChannel.Result? = null

    private val permissions =
        activity.registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { got ->
            val r = asked
            asked = null
            r?.success(if (got.isNotEmpty() && got.values.all { it }) "yes" else "no")
        }

    private val folder =
        activity.registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { res ->
            val r = picking
            picking = null
            val uri = res.data?.data
            if (r == null) return@registerForActivityResult
            if (res.resultCode != android.app.Activity.RESULT_OK || uri == null) return@registerForActivityResult r.success(null)
            try {
                cr.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                r.success(mapOf("id" to uri.toString(), "name" to folderName(uri)))
            } catch (e: Exception) {
                r.success(null)
            }
        }

    private fun needed(what: String) = when (what) {
        "contacts" -> arrayOf(Manifest.permission.READ_CONTACTS, Manifest.permission.WRITE_CONTACTS)
        "calendar" -> arrayOf(Manifest.permission.READ_CALENDAR, Manifest.permission.WRITE_CALENDAR)
        else -> emptyArray()
    }

    private fun may(what: String) = needed(what).all { activity.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, "localroll/extras").setMethodCallHandler { call, result ->
            val what = call.argument<String>("what") ?: ""
            fun later(f: () -> Any?) = work.execute {
                val v = try {
                    f()
                } catch (e: Throwable) {
                    null
                }
                activity.runOnUiThread { result.success(v) }
            }
            when (call.method) {
                "access" -> when {
                    what == "reminders" -> result.success("none")
                    may(what) -> result.success("yes")
                    call.argument<Boolean>("ask") != true -> result.success("ask")
                    asked != null -> result.success("no")
                    else -> {
                        asked = result
                        permissions.launch(needed(what))
                    }
                }
                "read" -> later {
                    when (what) {
                        "contacts" -> readContacts().toString()
                        "calendar" -> readEvents().toString()
                        else -> null
                    }
                }
                "add" -> {
                    val items = call.argument<String>("json") ?: "[]"
                    val title = call.argument<String>("title") ?: "Keepnear"
                    later {
                        when (what) {
                            "contacts" -> addContacts(JSONArray(items))
                            "calendar" -> addEvents(JSONArray(items), title)
                            else -> 0
                        }
                    }
                }
                "openSettings" -> {
                    try {
                        activity.startActivity(
                            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", activity.packageName, null))
                        )
                    } catch (e: Exception) {
                    }
                    result.success(null)
                }
                "folders" -> later {
                    cr.persistedUriPermissions.filter { it.isReadPermission && DocumentsContract.isTreeUri(it.uri) }
                        .map { mapOf("id" to it.uri.toString(), "name" to folderName(it.uri)) }
                }
                "pickFolder" -> if (picking != null) result.success(null) else {
                    picking = result
                    try {
                        folder.launch(
                            Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                        )
                    } catch (e: Exception) {
                        picking = null
                        result.success(null)
                    }
                }
                "dropFolder" -> {
                    try {
                        cr.releasePersistableUriPermission(Uri.parse(call.argument<String>("id")), Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    } catch (e: Exception) {
                    }
                    result.success(null)
                }
                "listFolder" -> later { listFolder(Uri.parse(call.argument<String>("id"))).toString() }
                "openFile" -> later { copyFile(Uri.parse(call.argument<String>("doc")), call.argument<String>("rel") ?: "file") }
                else -> result.notImplemented()
            }
        }
    }

    // ------------------------------------------------------------ contacts

    private fun phoneLabel(type: Int, custom: String?) = when (type) {
        Kinds.Phone.TYPE_MOBILE -> "mobile"
        Kinds.Phone.TYPE_HOME -> "home"
        Kinds.Phone.TYPE_WORK -> "work"
        Kinds.Phone.TYPE_MAIN -> "main"
        Kinds.Phone.TYPE_FAX_HOME -> "home fax"
        Kinds.Phone.TYPE_FAX_WORK -> "work fax"
        Kinds.Phone.TYPE_PAGER -> "pager"
        Kinds.Phone.TYPE_CUSTOM -> custom?.ifEmpty { null } ?: "other"
        else -> "other"
    }

    private fun phoneType(l: String) = when (l) {
        "mobile", "iphone" -> Kinds.Phone.TYPE_MOBILE
        "home" -> Kinds.Phone.TYPE_HOME
        "work" -> Kinds.Phone.TYPE_WORK
        "main" -> Kinds.Phone.TYPE_MAIN
        "home fax" -> Kinds.Phone.TYPE_FAX_HOME
        "work fax" -> Kinds.Phone.TYPE_FAX_WORK
        "pager" -> Kinds.Phone.TYPE_PAGER
        "other", "" -> Kinds.Phone.TYPE_OTHER
        else -> Kinds.Phone.TYPE_CUSTOM
    }

    // (E-mail and postal address share these numbers: 1 home, 2 work, 3 other, 0 custom.)
    private fun placeLabel(type: Int, custom: String?) = when (type) {
        1 -> "home"
        2 -> "work"
        0 -> custom?.ifEmpty { null } ?: "other"
        else -> "other"
    }

    private fun placeType(l: String) = when (l) {
        "home" -> 1
        "work" -> 2
        "other", "" -> 3
        else -> 0
    }

    private fun readContacts(): JSONArray {
        val all = LinkedHashMap<Long, JSONObject>()
        val d = ContactsContract.Data.CONTENT_URI
        val cols = arrayOf(
            ContactsContract.Data.CONTACT_ID, ContactsContract.Data.MIMETYPE,
            ContactsContract.Data.DATA1, ContactsContract.Data.DATA2, ContactsContract.Data.DATA3, ContactsContract.Data.DATA4,
            ContactsContract.Data.DATA5, ContactsContract.Data.DATA6, ContactsContract.Data.DATA7, ContactsContract.Data.DATA8,
            ContactsContract.Data.DATA9, ContactsContract.Data.DATA10,
        )
        val seen = HashSet<String>()
        cr.query(d, cols, null, null, ContactsContract.Data.CONTACT_ID)?.use { c ->
            while (c.moveToNext()) {
                val id = c.getLong(0)
                val mime = c.getString(1) ?: continue
                fun s(i: Int): String = try {
                    c.getString(i + 1) ?: ""
                } catch (e: Exception) {
                    ""
                }
                fun t(i: Int) = s(i).toIntOrNull() ?: 0
                val m = all.getOrPut(id) { JSONObject() }
                fun put(k: String, v: String) {
                    if (v.isNotBlank() && !m.has(k)) m.put(k, v)
                }
                // (Joined contacts say the same thing several times.)
                fun add(k: String, label: String, v: String) {
                    if (v.isBlank() || !seen.add("$id|$k|${if (k == "ph") v.filter { it.isDigit() } else v.lowercase()}")) return
                    (m.optJSONArray(k) ?: JSONArray().also { m.put(k, it) }).put(JSONArray().put(label).put(v))
                }
                when (mime) {
                    Kinds.StructuredName.CONTENT_ITEM_TYPE -> {
                        if (s(2).isBlank() && s(3).isBlank()) put("g", s(1))
                        put("g", s(2)); put("f", s(3)); put("px", s(4)); put("m", s(5)); put("sx", s(6))
                    }
                    Kinds.Phone.CONTENT_ITEM_TYPE -> add("ph", phoneLabel(t(2), s(3)), s(1))
                    Kinds.Email.CONTENT_ITEM_TYPE -> add("em", placeLabel(t(2), s(3)), s(1))
                    Kinds.Website.CONTENT_ITEM_TYPE -> add("ur", "homepage", s(1))
                    Kinds.Nickname.CONTENT_ITEM_TYPE -> put("nk", s(1))
                    Kinds.Organization.CONTENT_ITEM_TYPE -> {
                        put("o", s(1)); put("t", s(4)); put("d", s(5))
                    }
                    Kinds.StructuredPostal.CONTENT_ITEM_TYPE -> if (seen.add("$id|ad|${s(1)}")) {
                        val a = JSONObject().put("l", placeLabel(t(2), s(3))).put("s", s(4).ifBlank { s(1) })
                            .put("c", s(7)).put("r", s(8)).put("z", s(9)).put("y", s(10))
                        (m.optJSONArray("ad") ?: JSONArray().also { m.put("ad", it) }).put(a)
                    }
                    Kinds.Event.CONTENT_ITEM_TYPE ->
                        if (t(2) == Kinds.Event.TYPE_BIRTHDAY && Regex("(\\d{4}|-)-\\d{2}-\\d{2}").matches(s(1))) put("bd", s(1))
                }
            }
        }
        cr.query(
            d, arrayOf(ContactsContract.Data.CONTACT_ID, Kinds.Photo.PHOTO),
            "${ContactsContract.Data.MIMETYPE}=? AND ${Kinds.Photo.PHOTO} IS NOT NULL", arrayOf(Kinds.Photo.CONTENT_ITEM_TYPE), null,
        )?.use { c ->
            while (c.moveToNext()) {
                val m = all[c.getLong(0)] ?: continue
                val b = c.getBlob(1) ?: continue
                if (!m.has("im") && b.size < 200_000) m.put("im", Base64.encodeToString(b, Base64.NO_WRAP))
            }
        }
        val out = JSONArray()
        all.values.filter { it.length() > 0 }.forEach { out.put(it) }
        return out
    }

    private fun pairs(a: JSONArray?): List<Pair<String, String>> =
        (0 until (a?.length() ?: 0)).mapNotNull { i -> a!!.optJSONArray(i)?.let { it.optString(0) to it.optString(1) } }.filter { it.second.isNotBlank() }

    /** [here]: on this phone only, no account. */
    private fun contact(m: JSONObject, here: Boolean): ArrayList<ContentProviderOperation> {
        val ops = ArrayList<ContentProviderOperation>()
        ops.add(
            ContentProviderOperation.newInsert(ContactsContract.RawContacts.CONTENT_URI).apply {
                if (here) {
                    withValue(ContactsContract.RawContacts.ACCOUNT_TYPE, null)
                    withValue(ContactsContract.RawContacts.ACCOUNT_NAME, null)
                } else {
                    withValue(ContactsContract.RawContacts.STARRED, 0)
                }
            }.build()
        )
        fun row(mime: String, vararg v: Pair<String, Any?>) {
            if (v.all { it.second == null || it.second == "" }) return
            val b = ContentProviderOperation.newInsert(ContactsContract.Data.CONTENT_URI)
                .withValueBackReference(ContactsContract.Data.RAW_CONTACT_ID, 0)
                .withValue(ContactsContract.Data.MIMETYPE, mime)
            v.forEach { b.withValue(it.first, it.second) }
            ops.add(b.build())
        }
        fun s(k: String): String? = m.optString(k).ifBlank { null }
        row(
            Kinds.StructuredName.CONTENT_ITEM_TYPE,
            Kinds.StructuredName.GIVEN_NAME to s("g"), Kinds.StructuredName.FAMILY_NAME to s("f"), Kinds.StructuredName.MIDDLE_NAME to s("m"),
            Kinds.StructuredName.PREFIX to s("px"), Kinds.StructuredName.SUFFIX to s("sx"),
        )
        row(Kinds.Nickname.CONTENT_ITEM_TYPE, Kinds.Nickname.NAME to s("nk"))
        row(
            Kinds.Organization.CONTENT_ITEM_TYPE,
            Kinds.Organization.COMPANY to s("o"), Kinds.Organization.TITLE to s("t"), Kinds.Organization.DEPARTMENT to s("d"),
        )
        for ((l, v) in pairs(m.optJSONArray("ph"))) {
            row(Kinds.Phone.CONTENT_ITEM_TYPE, Kinds.Phone.NUMBER to v, Kinds.Phone.TYPE to phoneType(l), Kinds.Phone.LABEL to l)
        }
        for ((l, v) in pairs(m.optJSONArray("em"))) {
            row(Kinds.Email.CONTENT_ITEM_TYPE, Kinds.Email.ADDRESS to v, Kinds.Email.TYPE to placeType(l), Kinds.Email.LABEL to l)
        }
        for ((_, v) in pairs(m.optJSONArray("ur"))) {
            row(Kinds.Website.CONTENT_ITEM_TYPE, Kinds.Website.URL to v, Kinds.Website.TYPE to Kinds.Website.TYPE_OTHER)
        }
        m.optJSONArray("ad")?.let { l ->
            for (i in 0 until l.length()) {
                val a = l.optJSONObject(i) ?: continue
                row(
                    Kinds.StructuredPostal.CONTENT_ITEM_TYPE,
                    Kinds.StructuredPostal.STREET to a.optString("s"), Kinds.StructuredPostal.CITY to a.optString("c"),
                    Kinds.StructuredPostal.REGION to a.optString("r"), Kinds.StructuredPostal.POSTCODE to a.optString("z"),
                    Kinds.StructuredPostal.COUNTRY to a.optString("y"),
                    Kinds.StructuredPostal.TYPE to placeType(a.optString("l")), Kinds.StructuredPostal.LABEL to a.optString("l"),
                )
            }
        }
        row(Kinds.Event.CONTENT_ITEM_TYPE, Kinds.Event.START_DATE to s("bd"), Kinds.Event.TYPE to if (s("bd") == null) null else Kinds.Event.TYPE_BIRTHDAY)
        s("im")?.let {
            val b = try {
                Base64.decode(it, Base64.DEFAULT)
            } catch (e: Exception) {
                null
            }
            // (More does not fit through the door between two apps.)
            if (b != null && b.size < 500_000) row(Kinds.Photo.CONTENT_ITEM_TYPE, Kinds.Photo.PHOTO to b)
        }
        return ops
    }

    private fun addContacts(items: JSONArray): Int {
        var n = 0
        // Newer phones may allow new contacts only where their owner keeps
        // them (Settings of Contacts): then there.
        var here = true
        for (i in 0 until items.length()) {
            val m = items.optJSONObject(i) ?: continue
            for (place in if (here) listOf(true, false) else listOf(false)) {
                try {
                    cr.applyBatch(ContactsContract.AUTHORITY, contact(m, place))
                    n++
                    if (!place && n == 1) here = false
                    break
                } catch (e: Exception) {
                }
            }
        }
        return n
    }

    // ------------------------------------------------------------ calendar

    private fun dayFormat() = SimpleDateFormat("yyyy-MM-dd", Locale.US).apply { timeZone = TimeZone.getTimeZone("UTC") }

    /** "P1D", "PT3600S", "P1W" … in ms. */
    private fun duration(s: String?): Long {
        val m = Regex("([+-])?P(?:(\\d+)W)?(?:(\\d+)D)?(?:T(?:(\\d+)H)?(?:(\\d+)M)?(?:(\\d+)S)?)?").matchEntire(s ?: "") ?: return 0
        fun g(i: Int) = m.groupValues[i].toLongOrNull() ?: 0
        return ((g(2) * 7 + g(3)) * 86400 + g(4) * 3600 + g(5) * 60 + g(6)) * 1000
    }

    private fun readEvents(): JSONArray {
        val names = HashMap<Long, String>()
        cr.query(
            Calendars.CONTENT_URI, arrayOf(Calendars._ID, Calendars.CALENDAR_DISPLAY_NAME),
            "${Calendars.CALENDAR_ACCESS_LEVEL}>=${Calendars.CAL_ACCESS_CONTRIBUTOR}", null, null,
        )?.use { c -> while (c.moveToNext()) names[c.getLong(0)] = c.getString(1) ?: "" }
        val alarms = HashMap<Long, JSONArray>()
        cr.query(
            CalendarContract.Reminders.CONTENT_URI, arrayOf(CalendarContract.Reminders.EVENT_ID, CalendarContract.Reminders.MINUTES), null, null, null,
        )?.use { c -> while (c.moveToNext()) alarms.getOrPut(c.getLong(0)) { JSONArray() }.put(maxOf(0, c.getInt(1))) }
        val out = JSONArray()
        val day = dayFormat()
        cr.query(
            Events.CONTENT_URI,
            arrayOf(
                Events._ID, Events.CALENDAR_ID, Events.TITLE, Events.EVENT_LOCATION, Events.DESCRIPTION, Events.DTSTART, Events.DTEND,
                Events.DURATION, Events.ALL_DAY, Events.EVENT_TIMEZONE, Events.RRULE, Events.STATUS,
            ),
            "${Events.DELETED}=0", null, null,
        )?.use { c ->
            while (c.moveToNext()) {
                val cal = names[c.getLong(1)] ?: continue
                if (c.isNull(5) || (!c.isNull(11) && c.getInt(11) == Events.STATUS_CANCELED)) continue
                val start = c.getLong(5)
                val end = if (!c.isNull(6)) c.getLong(6) else start + duration(c.getString(7))
                val m = JSONObject().put("t", c.getString(2) ?: "").put("c", cal)
                c.getString(3)?.ifBlank { null }?.let { m.put("l", it) }
                c.getString(4)?.ifBlank { null }?.let { m.put("n", it) }
                if (c.getInt(8) == 1) {
                    m.put("sd", day.format(Date(start))).put("ed", day.format(Date(maxOf(end, start + 86400000))))
                } else {
                    m.put("s", start).put("e", maxOf(start, end))
                    c.getString(9)?.let { m.put("tz", it) }
                }
                c.getString(10)?.ifBlank { null }?.let { m.put("r", it.removePrefix("RRULE:").lineSequence().first()) }
                alarms[c.getLong(0)]?.let { m.put("al", it) }
                out.put(m)
            }
        }
        return out
    }

    /** A calendar of our own, on this phone only; used again the next time. */
    private fun ownCalendar(title: String): Long? {
        cr.query(
            Calendars.CONTENT_URI, arrayOf(Calendars._ID),
            "${Calendars.ACCOUNT_TYPE}=? AND ${Calendars.CALENDAR_DISPLAY_NAME}=?", arrayOf(CalendarContract.ACCOUNT_TYPE_LOCAL, title), null,
        )?.use { c -> if (c.moveToFirst()) return c.getLong(0) }
        val uri = Calendars.CONTENT_URI.buildUpon().appendQueryParameter(CalendarContract.CALLER_IS_SYNCADAPTER, "true")
            .appendQueryParameter(Calendars.ACCOUNT_NAME, "Keepnear")
            .appendQueryParameter(Calendars.ACCOUNT_TYPE, CalendarContract.ACCOUNT_TYPE_LOCAL).build()
        val v = ContentValues().apply {
            put(Calendars.ACCOUNT_NAME, "Keepnear")
            put(Calendars.ACCOUNT_TYPE, CalendarContract.ACCOUNT_TYPE_LOCAL)
            put(Calendars.NAME, title)
            put(Calendars.CALENDAR_DISPLAY_NAME, title)
            put(Calendars.CALENDAR_COLOR, 0xFF2F6BFF.toInt())
            put(Calendars.CALENDAR_ACCESS_LEVEL, Calendars.CAL_ACCESS_OWNER)
            put(Calendars.OWNER_ACCOUNT, "Keepnear")
            put(Calendars.VISIBLE, 1)
            put(Calendars.SYNC_EVENTS, 1)
        }
        return cr.insert(uri, v)?.let { ContentUris.parseId(it) }
    }

    private fun addEvents(items: JSONArray, title: String): Int {
        if (items.length() == 0) return 0
        val cal = ownCalendar(title) ?: return 0
        val day = dayFormat()
        var n = 0
        for (i in 0 until items.length()) {
            val m = items.optJSONObject(i) ?: continue
            try {
                val whole = m.has("sd")
                val start = if (whole) day.parse(m.getString("sd"))!!.time else m.getLong("s")
                val end = if (whole) {
                    val e = m.optString("ed").ifBlank { null }?.let { day.parse(it)?.time } ?: 0
                    maxOf(e, start + 86400000)
                } else maxOf(start, m.optLong("e", start))
                val rule = m.optString("r").ifBlank { null }
                val v = ContentValues().apply {
                    put(Events.CALENDAR_ID, cal)
                    put(Events.TITLE, m.optString("t"))
                    m.optString("l").ifBlank { null }?.let { put(Events.EVENT_LOCATION, it) }
                    val note = listOf(m.optString("n"), m.optString("u")).filter { it.isNotBlank() }.joinToString("\n")
                    if (note.isNotEmpty()) put(Events.DESCRIPTION, note)
                    put(Events.DTSTART, start)
                    put(Events.ALL_DAY, if (whole) 1 else 0)
                    put(Events.EVENT_TIMEZONE, if (whole) "UTC" else m.optString("tz").ifBlank { TimeZone.getDefault().id })
                    if (rule == null) put(Events.DTEND, end) else {
                        put(Events.RRULE, rule)
                        put(Events.DURATION, if (whole) "P${(end - start) / 86400000}D" else "PT${(end - start) / 1000}S")
                    }
                }
                val id = cr.insert(Events.CONTENT_URI, v)?.let { ContentUris.parseId(it) } ?: continue
                n++
                val al = m.optJSONArray("al")
                for (k in 0 until minOf(5, al?.length() ?: 0)) {
                    cr.insert(CalendarContract.Reminders.CONTENT_URI, ContentValues().apply {
                        put(CalendarContract.Reminders.EVENT_ID, id)
                        put(CalendarContract.Reminders.MINUTES, maxOf(0, al!!.optInt(k)))
                        put(CalendarContract.Reminders.METHOD, CalendarContract.Reminders.METHOD_ALERT)
                    })
                }
            } catch (e: Exception) {
            }
        }
        return n
    }

    // ------------------------------------------------------------- folders

    private fun folderName(tree: Uri): String {
        val id = DocumentsContract.getTreeDocumentId(tree)
        try {
            cr.query(
                DocumentsContract.buildDocumentUriUsingTree(tree, id), arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null,
            )?.use { c -> if (c.moveToFirst()) c.getString(0)?.let { return it } }
        } catch (e: Exception) {
        }
        return id.substringAfterLast('/').substringAfterLast(':').ifBlank { id }
    }

    private fun listFolder(tree: Uri): JSONArray {
        val out = JSONArray()
        val todo = ArrayDeque(listOf(DocumentsContract.getTreeDocumentId(tree) to ""))
        while (todo.isNotEmpty() && out.length() < 50000) {
            val (id, at) = todo.removeFirst()
            val c = cr.query(
                DocumentsContract.buildChildDocumentsUriUsingTree(tree, id),
                arrayOf(
                    DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                    DocumentsContract.Document.COLUMN_MIME_TYPE, DocumentsContract.Document.COLUMN_SIZE,
                    DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                ),
                null, null, null,
            ) ?: continue
            c.use {
                while (c.moveToNext()) {
                    val name = c.getString(1) ?: continue
                    if (name.startsWith(".")) continue
                    val rel = at + name.replace('/', '_')
                    if (c.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR) {
                        todo.add(c.getString(0) to "$rel/")
                    } else {
                        out.put(
                            JSONObject().put("rel", rel).put("size", c.getLong(3)).put("at", c.getLong(4))
                                .put("doc", DocumentsContract.buildDocumentUriUsingTree(tree, c.getString(0)).toString())
                        )
                    }
                }
            }
        }
        return out
    }

    /** A copy of our own to read. */
    private fun copyFile(doc: Uri, rel: String): String? {
        val dir = File(activity.cacheDir, "move-${UUID.randomUUID()}").apply { mkdirs() }
        val to = File(dir, rel.substringAfterLast('/'))
        return try {
            cr.openInputStream(doc)?.use { i -> to.outputStream().use { o -> i.copyTo(o, 1 shl 16) } } ?: return null
            to.path
        } catch (e: Exception) {
            dir.deleteRecursively()
            null
        }
    }
}
