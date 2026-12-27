package com.example.electrowave_mobile

import android.app.Activity
import android.app.job.*
import android.content.*
import android.content.pm.*
import android.graphics.drawable.Icon
import android.media.*
import android.net.Uri
import android.os.*
import android.provider.DocumentsContract
import com.github.dart_lang.jni.JniPlugin
import com.github.dart_lang.jni_flutter.JniFlutterPlugin
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.FlutterInjector
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.CancellationException
import java.util.concurrent.Executors

class ElectrowavePlatform(private val activity: MainActivity, private val channel:MethodChannel) {
    private var folderResult:MethodChannel.Result?=null
    /** Shared by the process: one of these is made for every activity, and their threads would outlive it. */
    private companion object {
        val executor=Executors.newSingleThreadExecutor()
        /** Apart from [executor]: playback waits for renders, and must not queue behind a ReplayGain run. */
        val renderExecutor=Executors.newSingleThreadExecutor()
        /** Asks other apps about their files, and must not wait for either of the above. */
        val openExecutor=Executors.newSingleThreadExecutor()
    }
    init {
        channel.setMethodCallHandler { call,result ->
            try { when(call.method) {
                "version" -> result.success(activity.packageManager.getPackageInfo(activity.packageName,0).versionName)
                "takeAction" -> {
                    // Reopening from Recents delivers the old shortcut intent again; acting on it would replace the queue.
                    val replayed=((activity.intent?.flags ?: 0) and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)!=0
                    result.success(if(replayed) null else activity.intent?.getStringExtra("electrowave_action"))
                    activity.intent?.removeExtra("electrowave_action")
                }
                "hasOpened" -> {
                    val replayed=((activity.intent?.flags ?: 0) and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY)!=0
                    if(replayed) activity.intent?.removeExtra(OpenedAudio.EXTRA)
                    result.success(activity.intent?.hasExtra(OpenedAudio.EXTRA)==true)
                }
                "takeOpened" -> {
                    val uri=activity.intent?.getStringExtra(OpenedAudio.EXTRA)?.let(Uri::parse)
                    activity.intent?.removeExtra(OpenedAudio.EXTRA)
                    if(uri==null) {result.success(null);return@setMethodCallHandler}
                    openExecutor.execute {
                        val path=OpenedAudio.path(activity,uri)
                        activity.runOnUiThread{result.success(path)}
                    }
                }
                "pathsOf" -> {
                    val uris=call.argument<List<String>>("uris")!!.map(Uri::parse)
                    openExecutor.execute {
                        val paths=uris.map{OpenedAudio.path(activity,it)}
                        activity.runOnUiThread{result.success(paths)}
                    }
                }
                "shortcuts" -> { shortcuts();result.success(null) }
                "output" -> {
                    val audio=activity.getSystemService(Context.AUDIO_SERVICE) as AudioManager
                    val devices=audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                    result.success(when { devices.any{it.type==AudioDeviceInfo.TYPE_BLUETOOTH_A2DP || it.type==26 || it.type==27}->"bluetooth"
                        devices.any{it.type in intArrayOf(AudioDeviceInfo.TYPE_WIRED_HEADPHONES,AudioDeviceInfo.TYPE_WIRED_HEADSET,AudioDeviceInfo.TYPE_USB_HEADSET)}->"headphones"
                        else->"speaker" })
                }
                "pickBackupFolder" -> {
                    check(folderResult==null) {"Folder picker already open"};folderResult=result
                    try {
                        activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION),8201)
                    } catch(e:Exception) {
                        // No picker on this device. Left set, every later try would say one is already open.
                        folderResult=null
                        throw e
                    }
                }
                "configureBackups" -> {
                    val uri=call.argument<String>("uri")
                    val prefs=activity.getSharedPreferences("electrowave_backup",0)
                    val previous=prefs.getString("uri",null)
                    prefs.edit().putString("uri",uri).apply()
                    val scheduler=activity.getSystemService(Context.JOB_SCHEDULER_SERVICE) as JobScheduler
                    if(uri!=null && previous==uri && scheduler.allPendingJobs.any{it.id==8202}) {result.success(null);return@setMethodCallHandler}
                    scheduler.cancel(8202)
                    if(uri!=null) scheduler.schedule(JobInfo.Builder(8202,ComponentName(activity,BackupJob::class.java)).setPeriodic(7*24*60*60*1000L).setPersisted(true).build())
                    result.success(null)
                }
                "writeBackup" -> { val bytes=call.argument<ByteArray>("bytes")!!;val uri=call.argument<String>("uri")!!
                    executor.execute { try { BackupFiles.write(activity,uri,bytes);activity.runOnUiThread{result.success(null)} } catch(e:Exception){activity.runOnUiThread{result.error("backup",e.message,null)}} }
                }
                "crossfeedFile" -> {val path=call.argument<String>("path")!!
                    val mix=call.argument<Boolean>("mix") ?: true;val trim=call.argument<Boolean>("trim") ?: false;val request=AudioAnalysis.renderRequest.get()
                    renderExecutor.execute {
                        try {
                            val rendered=AudioAnalysis.crossfeed(path,File(activity.cacheDir,"crossfeed"),mix,trim,request)
                            activity.runOnUiThread{result.success(rendered)}
                        } catch(e:CancellationException) {
                            activity.runOnUiThread{result.error("cancelled",null,null)}
                        } catch(e:Exception) {
                            activity.runOnUiThread{result.error("crossfeed",e.message,null)}
                        }
                    }
                }
                "cancelRenders" -> {AudioAnalysis.renderRequest.incrementAndGet();result.success(null)}
                "renderProgress" -> result.success(AudioAnalysis.renderProgress)
                "analyze" -> { val path=call.argument<String>("path")!!
                    executor.execute { try { val data=AudioAnalysis.analyze(path);activity.runOnUiThread{result.success(data)} } catch(e:Exception){activity.runOnUiThread{result.error("decode",e.message,null)}} }
                }
                else -> result.notImplemented()
            } } catch(e:Exception) { result.error("platform",e.message,null) }
        }
    }
    fun activityResult(request:Int,code:Int,data:Intent?):Boolean {
        if(request!=8201) return false
        val result=folderResult;folderResult=null
        val uri=data?.data
        if(code!=Activity.RESULT_OK || uri==null) {result?.success(null);return true}
        try {
            activity.contentResolver.takePersistableUriPermission(uri,Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            result?.success(uri.toString())
        } catch(e:Exception) { result?.error("folder",e.message,null) }
        return true
    }
    private fun shortcuts() {
        if(Build.VERSION.SDK_INT<25) return
        val manager=activity.getSystemService(ShortcutManager::class.java)
        manager.dynamicShortcuts=listOf("shuffle" to "Shuffle all","resume" to "Resume","favorites" to "Favourites").map { (action,label) ->
            ShortcutInfo.Builder(activity,action).setShortLabel(label).setIcon(Icon.createWithResource(activity,R.drawable.ic_stat_electrowave))
                .setIntent(Intent(activity,MainActivity::class.java).setAction(Intent.ACTION_VIEW).putExtra("electrowave_action",action)).build()
        }
    }
}

object BackupFiles {
    fun write(context:Context,tree:String,bytes:ByteArray) {
        val resolver=context.contentResolver;val root=Uri.parse(tree)
        val parent=DocumentsContract.buildDocumentUriUsingTree(root,DocumentsContract.getTreeDocumentId(root))
        val name="electrowave-auto-${System.currentTimeMillis()}.ewbackup"
        val uri=DocumentsContract.createDocument(resolver,parent,"application/octet-stream","$name.tmp") ?: error("Cannot create backup")
        try {
            resolver.openOutputStream(uri,"wt")!!.use{it.write(bytes);it.flush()}
            DocumentsContract.renameDocument(resolver,uri,name) ?: error("Cannot finish backup")
        } catch(e:Exception) { try{DocumentsContract.deleteDocument(resolver,uri)}catch(_:Exception){};throw e }
        val children=DocumentsContract.buildChildDocumentsUriUsingTree(root,DocumentsContract.getTreeDocumentId(root))
        val entries=ArrayList<Pair<String,String>>()
        resolver.query(children,arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID,DocumentsContract.Document.COLUMN_DISPLAY_NAME),null,null,null)?.use { c ->
            while(c.moveToNext()) {val n=c.getString(1);if(n.startsWith("electrowave-auto-") && n.endsWith(".ewbackup")) entries.add(n to c.getString(0))}
        }
        for(entry in entries.sortedByDescending{it.first}.drop(5)) {
            // The new backup is safely written; an old one that won't go is no failure.
            try {DocumentsContract.deleteDocument(resolver,DocumentsContract.buildDocumentUriUsingTree(root,entry.second))} catch(_:Exception) {}
        }
    }
}

/** Boots only the offline backup entry point; playback is never started here. */
class BackupJob:JobService() {
    private companion object {
        /** A backup can be large and its folder may be in the cloud: never on the main thread. */
        val executor=Executors.newSingleThreadExecutor()
    }
    private var engine:FlutterEngine?=null
    override fun onStartJob(params:JobParameters):Boolean {
        val loader=FlutterInjector.instance().flutterLoader();loader.startInitialization(this);loader.ensureInitializationComplete(this,null)
        // Without the usual plugins: attaching audio_service binds its service, which starts the whole app and its
        // player in the background. The worker only needs path_provider, which goes through these two.
        val worker=FlutterEngine(this,null,false);engine=worker
        worker.plugins.add(JniPlugin());worker.plugins.add(JniFlutterPlugin())
        val main=Handler(mainLooper)
        MethodChannel(worker.dartExecutor.binaryMessenger,"electrowave/backup_worker").setMethodCallHandler { call,result ->
            when(call.method) {
                "config" -> result.success(getSharedPreferences("electrowave_backup",0).getString("uri",null))
                "write" -> {val uri=call.argument<String>("uri")!!;val bytes=call.argument<ByteArray>("bytes")!!
                    executor.execute {
                        val failure=try {BackupFiles.write(this,uri,bytes);null} catch(e:Exception) {e}
                        // The system may have stopped the job, and its engine with it, in the meantime.
                        main.post{if(engine===worker) {if(failure==null) result.success(null) else result.error("backup",failure.message,null)}}
                    }
                }
                "finished" -> {result.success(null);main.post{if(engine===worker) {engine=null;jobFinished(params,call.arguments==false);worker.destroy()}}}
                else->result.notImplemented()
            }
        }
        worker.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint(loader.findAppBundlePath(),"backupWorker"))
        return true
    }
    override fun onStopJob(params:JobParameters):Boolean {engine?.destroy();engine=null;return true}
}
