package com.ct106.flux_remote.core

import com.ct106.flux_remote.model.*
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.runtime.mutableStateOf
import okhttp3.OkHttpClient
import okhttp3.RequestBody
import retrofit2.Response
import retrofit2.Retrofit
import retrofit2.http.*
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.RequestBody.Companion.toRequestBody
import kotlinx.serialization.json.contentOrNull
import okhttp3.ResponseBody
import com.jakewharton.retrofit2.converter.kotlinx.serialization.asConverterFactory
import java.util.concurrent.TimeUnit

interface FluxRemoteApi {
    @POST("api/auth/login")
    suspend fun login(@Body credentials: Map<String, String>): Response<ActionResponse>

    @GET("api/settings")
    suspend fun getSettings(): Response<ServerSettingsResponse>

    @GET("api/system/stats")
    suspend fun getStats(): Response<RemoteStatsResponse>

    @Streaming
    @POST("api/system/command")
    suspend fun executeCommand(@Body body: Map<String, String>): Response<ResponseBody>

    // Docker
    @GET("api/docker/containers")
    suspend fun getDockerContainers(): Response<DockerResponse>

    @GET("api/docker/images")
    suspend fun getDockerImages(): Response<DockerImageResponse>

    @POST("api/docker/action")
    suspend fun dockerAction(@Body body: Map<String, String>): Response<ActionResponse>

    @GET("api/docker/logs")
    suspend fun getDockerLogs(@Query("id") id: String): Response<GenericLogResponse>

    // Nginx
    @GET("api/nginx/sites")
    suspend fun getNginxSites(): Response<NginxResponse>

    @POST("api/nginx/action")
    suspend fun nginxAction(@Body body: Map<String, String>): Response<ActionResponse>

    @POST("api/nginx/site/action")
    suspend fun nginxSiteAction(@Body body: Map<String, String>): Response<ActionResponse>

    // Processes
    @GET("api/system/processes")
    suspend fun getProcesses(@Query("sort") sort: String = "cpu"): Response<ProcessResponse>

    @GET("api/system/processes")
    suspend fun getProcessDetail(@Query("pid") pid: String): Response<DetailedProcessResponse>

    @POST("api/system/processes")
    suspend fun processAction(@Body body: Map<String, String>): Response<ActionResponse>

    // Ports
    @GET("api/system/ports")
    suspend fun getPorts(): Response<PortsResponse>

    @POST("api/system/ports")
    suspend fun portAction(@Body body: Map<String, String>): Response<ActionResponse>

    // Logs
    @GET("api/logs")
    suspend fun getLogs(): Response<LogResponse>

    @GET("api/logs")
    suspend fun getLogContent(@Query("file") path: String): Response<LogResponse>

    // Configs
    @GET("api/configs")
    suspend fun getConfigs(): Response<ConfigResponse>

    @POST("api/configs")
    suspend fun configAction(@Body body: Map<String, String>): Response<ConfigResponse>

    // Launch Agent
    @GET("api/launchagent/list")
    suspend fun getLaunchAgents(@Query("type") type: String = "agent"): Response<LaunchAgentResponse>
    
    @POST("api/launchagent/action")
    suspend fun launchAgentAction(@Body body: Map<String, String>): Response<ActionResponse>

    @POST("api/settings")
    suspend fun updateSettings(@Body settings: ServerSettings): Response<ActionResponse>

    @GET("api/system/screenshot")
    suspend fun getScreenshot(): Response<ScreenshotResponse>
}

class RemoteAPIClient(val serverManager: ServerManager) {
    private var currentRetrofit: Retrofit? = null
    private var currentApi: FluxRemoteApi? = null
    
    // Feature toggles and config state
    var features by mutableStateOf(FeatureToggles())
    /**
     * Whether the server has the PF firewall API. Servers deployed without config.example.json
     * don't report `features.firewall`, so this is probed via /api/firewall (404 = not supported).
     */
    var firewallAvailable by mutableStateOf(false)

    val isFirewallEnabled: Boolean
        get() = firewallAvailable && features.firewall != false
    var aiConfig by mutableStateOf<AIConfig?>(null)
    var dashboardStats by mutableStateOf<RemoteSystemStats?>(null)
    var dashboardHistory = mutableListOf<MetricPoint>()
    
    // Caches
    var processItems by mutableStateOf<List<RemoteProcess>>(emptyList())
    var portGroups by mutableStateOf<List<PortProcessGroup>>(emptyList())
    var portSummary by mutableStateOf(PortSummary())
    var logItems by mutableStateOf<List<LogItem>>(emptyList())
    var configItems by mutableStateOf<List<ConfigItem>>(emptyList())
    var agentItems by mutableStateOf<List<LaunchAgentItem>>(emptyList())
    var dockerContainers by mutableStateOf<List<DockerContainer>>(emptyList())
    var dockerImages by mutableStateOf<List<DockerImage>>(emptyList())
    var nginxSites by mutableStateOf<List<NginxSite>>(emptyList())
    var isNginxRunning by mutableStateOf<Boolean?>(null)
    var nginxPids by mutableStateOf<List<String>>(emptyList())
    var nginxBinPath by mutableStateOf("")

    val baseURL: String?
        get() = serverManager.getSelectedServer()?.baseURL

    companion object {
        private val cookieStore = mutableMapOf<String, List<okhttp3.Cookie>>()
    }
    
    private val okHttpClient = OkHttpClient.Builder()
        .connectTimeout(5, TimeUnit.SECONDS)
        .readTimeout(10, TimeUnit.SECONDS)
        .cookieJar(object : okhttp3.CookieJar {
            override fun saveFromResponse(url: okhttp3.HttpUrl, cookies: List<okhttp3.Cookie>) {
                cookieStore[url.host] = cookies
            }
            override fun loadForRequest(url: okhttp3.HttpUrl): List<okhttp3.Cookie> {
                return cookieStore[url.host] ?: listOf()
            }
        })
        .addInterceptor { chain ->
            val request = chain.request().newBuilder()
                .header("User-Agent", "FluxRemote/1.0 (Android)")
                .header("Accept", "application/json")
                .build()
            chain.proceed(request)
        }
        .build()

    fun getApi(forServer: ServerConfig? = null): FluxRemoteApi? {
        val server = forServer ?: serverManager.getSelectedServer() ?: return null
        val baseUrl = server.baseURL
        
        if (currentRetrofit?.baseUrl()?.toString() != baseUrl) {
            currentRetrofit = Retrofit.Builder()
                .baseUrl(baseUrl)
                .client(okHttpClient)
                .addConverterFactory(jsonConverter())
                .build()
            currentApi = currentRetrofit?.create(FluxRemoteApi::class.java)
        }
        return currentApi
    }

    private fun jsonConverter(): retrofit2.Converter.Factory {
        val json = kotlinx.serialization.json.Json { 
            ignoreUnknownKeys = true 
            coerceInputValues = true
        }
        val contentType = "application/json".toMediaType()
        return json.asConverterFactory(contentType)
    }

    suspend fun login(credentials: Map<String, String>, server: ServerConfig): Boolean {
        try {
            val api = getApi(server) ?: return false
            val response = api.login(credentials)
            if (response.isSuccessful && response.body()?.success == true) {
                serverManager.setAuthenticated(server.id, true)
                if (server.rememberPassword) {
                    serverManager.setPassword(server.id, credentials["password"])
                }
                
                // Fetch features and AI config after login
                val settingsResponse = api.getSettings()
                if (settingsResponse.isSuccessful) {
                    settingsResponse.body()?.data?.let { settings ->
                        features = settings.features ?: FeatureToggles()
                        aiConfig = settings.ai
                    }
                }
                refreshFirewallAvailability(server)
                
                return true
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }
        return false
    }

    // Firewall

    private val firewallJson = kotlinx.serialization.json.Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
    }

    private val firewallErrorCodes = setOf(
        "unauthorized", "forbidden", "setup_required", "permission_denied", "upgrade_required",
        "unavailable", "conflict", "management_access", "invalid_request", "unsupported_media_type",
        "request_size", "policy", "rule", "rule_limit", "port", "sources", "source_address"
    )

    /**
     * Calls /api/firewall. GET reads status, PUT applies a policy, POST installs the PF helper
     * on the server Mac. Throws [FirewallRequestException] with a web-compatible error code.
     */
    suspend fun firewallRequest(
        method: String = "GET",
        body: FirewallApplyRequest? = null,
        allowRelogin: Boolean = true
    ): FirewallStatus = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
        val server = serverManager.getSelectedServer() ?: throw FirewallRequestException("unavailable")
        val url = server.baseURL.toHttpUrlOrNull()?.resolve("api/firewall")
            ?: throw FirewallRequestException("unavailable")

        // The helper may take up to 25s; installation waits for an admin prompt on the Mac.
        val timeout = if (method == "POST") 200L else 40L
        val client = okHttpClient.newBuilder()
            .readTimeout(timeout, TimeUnit.SECONDS)
            .callTimeout(timeout + 10, TimeUnit.SECONDS)
            .build()

        val builder = okhttp3.Request.Builder().url(url).header("Cache-Control", "no-cache")
        if (method != "GET") {
            // PUT/POST are guarded by a same-origin check on the server.
            val defaultPort = okhttp3.HttpUrl.defaultPort(url.scheme)
            val host = if (url.host.contains(":")) "[${url.host}]" else url.host
            val port = if (url.port == defaultPort) "" else ":${url.port}"
            builder.header("Origin", "${url.scheme}://$host$port")
        }
        val requestBody = body?.let {
            firewallJson.encodeToString(FirewallApplyRequest.serializer(), it)
                .toRequestBody("application/json".toMediaType())
        } ?: if (method == "GET") null else ByteArray(0).toRequestBody(null)
        builder.method(method, requestBody)

        val (status, text) = try {
            client.newCall(builder.build()).execute().use { it.code to it.body?.string().orEmpty() }
        } catch (e: Exception) {
            throw FirewallRequestException("unavailable")
        }
        val json = try {
            firewallJson.parseToJsonElement(text) as? kotlinx.serialization.json.JsonObject
        } catch (_: Exception) {
            null
        }

        if (status in 200..299) {
            return@withContext try {
                firewallJson.decodeFromString(FirewallStatus.serializer(), text)
            } catch (_: Exception) {
                throw FirewallRequestException(if (json?.containsKey("policy") == true) "upgrade_required" else "unavailable")
            }
        }

        if (status == 401 && allowRelogin && server.autoLogin) {
            val username = server.username
            val password = serverManager.getPassword(server.id)
            if (username != null && password != null &&
                login(mapOf("username" to username, "password" to password), server)
            ) {
                return@withContext firewallRequest(method, body, allowRelogin = false)
            }
        }

        val raw = (json?.get("error") as? kotlinx.serialization.json.JsonPrimitive)?.contentOrNull
        val code = when {
            raw == "request" || raw == "invalid" -> "invalid_request"
            raw == "Unauthorized" || raw == "Invalid token" -> "unauthorized"
            raw != null && raw in firewallErrorCodes -> raw
            status == 401 -> "unauthorized"
            status == 403 -> "forbidden"
            status == 404 -> "not_supported"
            status == 413 -> "request_size"
            status == 415 -> "unsupported_media_type"
            else -> "unavailable"
        }
        throw FirewallRequestException(code)
    }

    suspend fun refreshFirewallAvailability(forServer: ServerConfig? = null) {
        if (features.firewall != null) {
            firewallAvailable = true
            return
        }
        firewallAvailable = false
        val server = forServer ?: serverManager.getSelectedServer() ?: return
        val url = server.baseURL.toHttpUrlOrNull()?.resolve("api/firewall") ?: return
        val status = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
            try {
                okHttpClient.newBuilder().readTimeout(30, TimeUnit.SECONDS).build()
                    .newCall(okhttp3.Request.Builder().url(url).build())
                    .execute().use { it.code }
            } catch (_: Exception) {
                null
            }
        } ?: return
        // 401 means we couldn't tell; anything else (incl. 503 setup_required) means the route exists.
        if (status != 401) firewallAvailable = status != 404
    }

    suspend fun fetchStats(server: ServerConfig): RemoteSystemStats? {
        return try {
            val response = getApi(server)?.getStats()
            if (response?.isSuccessful == true && response.body()?.success == true) {
                response.body()?.data
            } else {
                null
            }
        } catch (_: Exception) {
            null
        }
    }
}
