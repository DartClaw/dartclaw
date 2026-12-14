import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_google_chat/dartclaw_google_chat.dart';
import 'package:dartclaw_signal/dartclaw_signal.dart';
import 'package:dartclaw_whatsapp/dartclaw_whatsapp.dart';

import '../audit/audit_log_reader.dart';
import '../api/channel_access_service.dart';
import '../api/guard_editor_service.dart';
import '../health/health_service.dart';
import '../improvement/improvement_inbox.dart';
import '../knowledge/knowledge_read_authority.dart';
import '../memory/memory_status_service.dart';
import '../memory/memory_admin_service.dart';
import '../memory/memory_prune_service.dart';
import '../observability/run_metrics_query.dart';
import '../provider_status_service.dart';
import '../runtime_config.dart';
import '../scheduling/pending_schedule_change.dart';
import '../scheduling/schedule_service.dart';
import 'page_registry.dart';
import 'settings/settings_surface.dart';
import 'pages/health_page.dart';
import 'pages/improvements_page.dart';
import 'pages/knowledge_hub_page.dart';
import 'pages/kg_timeline_page.dart';
import 'pages/memory_page.dart';
import 'pages/projects_page.dart';
import 'pages/run_metrics_page.dart';
import 'pages/runs_page.dart';
import 'pages/scheduling_page.dart';
import 'pages/settings_page.dart';
import 'pages/tasks_page.dart';
import 'pages/workflows_page.dart';

/// Registers the built-in system [DashboardPage]s with [registry].
///
/// [hasTaskService] registers the task pages (New Task dialog, task detail, the `/tasks` redirect) whatever
/// [showTasks] says; [showTasks] keys the runs page's New task action, and with [showWorkflows] decides whether the
/// runs page is registered. Runs registers before Workflows, which sets their order in the Work group; Improvements
/// follows them wherever [improvementInbox] exists beside the workflow service. [runMetrics] adds the runs page's
/// Metrics tab wherever the runs page is registered.
void registerSystemDashboardPages(
  PageRegistry registry, {
  HealthService? healthService,
  WorkerState? Function()? workerStateGetter,
  WhatsAppChannel? whatsAppChannel,
  SignalChannel? signalChannel,
  GoogleChatChannel? googleChatChannel,
  GuardChain? guardChain,
  ProviderStatusService? providerStatus,
  RuntimeConfig? Function()? runtimeConfigGetter,
  ConfigWriter? configWriter,
  MemoryStatusService? Function()? memoryStatusServiceGetter,
  MemoryAdminService? Function()? memoryAdminServiceGetter,
  MemoryPruneService? Function()? memoryPruneServiceGetter,
  ScheduleService? Function()? scheduleServiceGetter,
  Future<void> Function()? schedulingJobsApplier,
  PendingScheduleChangeStore? pendingScheduleChanges,
  FullTextIndex? Function()? memoryIndexGetter,
  SearchBackend? Function()? searchBackendGetter,
  MemoryCorpusService? Function()? memoryCorpusGetter,
  TemporalKnowledgeGraphService? Function()? kgServiceGetter,
  KnowledgeReadAuthority? Function()? knowledgeReadAuthorityGetter,
  DartclawConfig? config,
  AuditLogReader? auditReader,
  SettingsSurface? settingsSurface,
  ChannelAccessService? channelAccessService,
  GuardEditorService? guardEditorService,
  Map<String, dynamic> Function()? pubsubHealthGetter,
  bool showHealth = true,
  bool showMemory = true,
  bool showScheduling = true,
  bool showTasks = true,
  bool hasTaskService = false,
  bool showWorkflows = false,
  ProjectService? projectService,
  PromptJobRunRepository? promptJobRuns,
  RunMetricsQuery? runMetrics,
  ImprovementInbox? improvementInbox,
}) {
  if (showHealth) {
    registry.register(
      HealthDashboardPage(
        healthService: healthService,
        workerStateGetter: workerStateGetter,
        auditReader: auditReader,
        pubsubHealthGetter: pubsubHealthGetter,
      ),
    );
  }
  registry.register(
    SettingsPage(
      healthService: healthService,
      workerStateGetter: workerStateGetter,
      whatsAppChannel: whatsAppChannel,
      signalChannel: signalChannel,
      googleChatChannel: googleChatChannel,
      guardChain: guardChain,
      providerStatus: providerStatus,
      settingsSurface: settingsSurface,
      channelAccessService: channelAccessService,
      guardEditorService: guardEditorService,
    ),
  );
  if (showMemory) {
    registry.register(
      MemoryPage(
        memoryStatusServiceGetter: memoryStatusServiceGetter,
        memoryAdminServiceGetter: memoryAdminServiceGetter,
        memoryPruneServiceGetter: memoryPruneServiceGetter,
      ),
    );
  }
  registry.register(
    KnowledgeHubPage(
      hubGetter: () {
        final workspaceDir = config?.workspaceDir;
        final memoryIndex = memoryIndexGetter?.call();
        final searchBackend = searchBackendGetter?.call();
        final memoryCorpus = memoryCorpusGetter?.call();
        final kg = kgServiceGetter?.call();
        final knowledgeReads = knowledgeReadAuthorityGetter?.call();
        if (workspaceDir == null ||
            memoryIndex == null ||
            searchBackend == null ||
            memoryCorpus == null ||
            kg == null ||
            knowledgeReads == null) {
          return null;
        }
        return knowledgeHubServiceForWorkspace(
          workspaceDir: workspaceDir,
          memoryIndex: memoryIndex,
          searchBackend: searchBackend,
          memoryCorpus: memoryCorpus,
          kg: kg,
          knowledgeReads: knowledgeReads,
        );
      },
    ),
  );
  registry.register(KgTimelinePage(kgGetter: kgServiceGetter));
  if (showScheduling) {
    registry.register(
      SchedulingPage(
        runtimeConfigGetter: runtimeConfigGetter,
        configWriter: configWriter,
        scheduleServiceGetter: scheduleServiceGetter,
        applyJobs: schedulingJobsApplier,
        pendingChanges: pendingScheduleChanges,
      ),
    );
  }
  if (hasTaskService) {
    registry.register(TasksPage());
  }
  if (projectService != null) {
    registry.register(ProjectsPage());
  }
  if (showTasks || showWorkflows) {
    registry.register(RunsPage(promptJobRuns: promptJobRuns, showTasks: showTasks, metricsTab: runMetrics != null));
    if (runMetrics != null) registry.register(RunMetricsPage(query: runMetrics, showTasks: showTasks));
  }
  if (showWorkflows) {
    registry.register(WorkflowsPage());
    if (improvementInbox != null) registry.register(ImprovementsPage(improvementInbox));
  }
}
