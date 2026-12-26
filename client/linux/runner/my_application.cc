#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#include <string.h>

#include "flutter/generated_plugin_registrant.h"

// T09 Linux 桌面集成：
// - MethodChannel `relaydrop/linux` 与 Dart 侧
//   lib/platform/linux/linux_window.dart 对接：窗口显隐/聚焦、
//   关窗最小化到托盘、退出；
// - 拖拽文件到窗口（text/uri-list，Wayland/X11 通用）经
//   onFilesDropped 把路径发给 Dart 触发发送流程；
// - 单实例：再次启动只聚焦已有窗口（配合托盘/开机自启）。

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  GtkWindow* window;
  FlView* view;
  FlMethodChannel* channel;
  gboolean close_to_tray;
  gboolean start_hidden;
  gboolean window_shown_once;
  // 窗口被 hide 过（托盘驻留/静默启动）后，下次 map 时需要
  // 强制 FlView 重新 map，见 remap_view_cb 说明。
  gboolean needs_view_remap;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  if (self->start_hidden && !self->window_shown_once) {
    // 静默启动（开机自启带 --hidden）：首帧不弹窗口，只进托盘。
    // 托盘不可用时 Dart 集成层会调 presentWindow 降级显示。
    g_message("RelayDrop: first-frame, start_hidden=true, keep hidden");
    self->needs_view_remap = TRUE;
    return;
  }
  self->window_shown_once = TRUE;
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// 托盘恢复黑屏根因（Flutter 3.50 已知问题，上游 #197829
// 在 3.50 之后修复）：Wayland 下 gtk_widget_hide 会销毁顶层
// 窗口的 wl_surface，Flutter 的渲染 subsurface 挂在旧表面
// 上。引擎本应在 FlView 重新 map 时把 subsurface 迁到新
// 表面（update_parent_surface），但子控件 map 时新顶层表面
// 往往还没建好，迁移被跳过，之后再没人触发，窗口恢复后
// mapped=true、尺寸正常却一直黑。PR #31 的 queue_draw/
// queue_resize 救不了，因为 subsurface 根本不在新表面上。
// 上游修法是监听顶层窗口 map-event 再迁移；我们改不了
// 引擎，替代做法：顶层窗口 map 后把 FlView 子控件
// hide/show 一次，强制其重新 map，此时新父表面已存在，
// 引擎的 map 处理会把 subsurface 迁过去并请求新帧。
static gboolean remap_view_cb(gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->view == nullptr || self->window == nullptr) {
    return G_SOURCE_REMOVE;
  }
  GtkWidget* view_widget = GTK_WIDGET(self->view);
  g_message("RelayDrop: remap view, window mapped=%s view mapped=%s",
            gtk_widget_get_mapped(GTK_WIDGET(self->window)) ? "true"
                                                             : "false",
            gtk_widget_get_mapped(view_widget) ? "true" : "false");
  gtk_widget_hide(view_widget);
  gtk_widget_show(view_widget);
  gtk_widget_grab_focus(view_widget);
  gtk_widget_queue_resize(view_widget);
  gtk_widget_queue_draw(GTK_WIDGET(self->window));
  if (self->channel != nullptr) {
    fl_method_channel_invoke_method(self->channel, "onWindowShown", nullptr,
                                    nullptr, nullptr, nullptr);
  }
  return G_SOURCE_REMOVE;
}

// 顶层窗口 map 后（新 wl_surface 已建好）再做 FlView remap。
static gboolean window_map_event_cb(GtkWidget* widget,
                                    GdkEvent* event,
                                    gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->needs_view_remap) {
    self->needs_view_remap = FALSE;
    g_message("RelayDrop: window map-event, schedule view remap");
    g_idle_add(remap_view_cb, self);
  }
  return FALSE;
}

static gboolean redraw_view_cb(gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  if (self->view != nullptr) {
    GtkWidget* view_widget = GTK_WIDGET(self->view);
    g_message("RelayDrop: redraw kick, view mapped=%s allocated=%dx%d",
              gtk_widget_get_mapped(view_widget) ? "true" : "false",
              gtk_widget_get_allocated_width(view_widget),
              gtk_widget_get_allocated_height(view_widget));
    gtk_widget_queue_resize(view_widget);
    gtk_widget_queue_draw(view_widget);
  }
  if (self->channel != nullptr) {
    fl_method_channel_invoke_method(self->channel, "onWindowShown", nullptr,
                                    nullptr, nullptr, nullptr);
  }
  return G_SOURCE_REMOVE;
}

static void present_window(MyApplication* self) {
  if (self->window == nullptr) {
    return;
  }
  GtkWidget* window_widget = GTK_WIDGET(self->window);
  g_message("RelayDrop: presentWindow, mapped=%s visible=%s",
            gtk_widget_get_mapped(window_widget) ? "true" : "false",
            gtk_widget_get_visible(window_widget) ? "true" : "false");
  self->window_shown_once = TRUE;
  gtk_widget_show(window_widget);
  gtk_window_present(self->window);
  if (self->view != nullptr) {
    gtk_widget_grab_focus(GTK_WIDGET(self->view));
  }
  // 正常路径：show 触发顶层 map-event，由它调度 FlView
  // remap。若窗口其实已 mapped（map-event 不会再来）但仍
  // 欠一次 remap，直接调度。
  if (self->needs_view_remap && gtk_widget_get_mapped(window_widget)) {
    self->needs_view_remap = FALSE;
    g_idle_add(remap_view_cb, self);
  }
  redraw_view_cb(self);
  g_timeout_add(120, redraw_view_cb, self);
}

// Dart -> runner 方法调用。
static void method_call_cb(FlMethodChannel* channel,
                           FlMethodCall* method_call,
                           gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  const gchar* name = fl_method_call_get_name(method_call);
  g_autoptr(FlMethodResponse) response = nullptr;

  if (strcmp(name, "showWindow") == 0 || strcmp(name, "presentWindow") == 0) {
    present_window(self);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(name, "hideWindow") == 0) {
    if (self->window != nullptr) {
      self->needs_view_remap = TRUE;
      gtk_widget_hide(GTK_WIDGET(self->window));
    }
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(name, "setCloseToTray") == 0) {
    FlValue* args = fl_method_call_get_args(method_call);
    self->close_to_tray =
        args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_BOOL &&
        fl_value_get_bool(args);
    g_message("RelayDrop: setCloseToTray=%s",
              self->close_to_tray ? "true" : "false");
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
  } else if (strcmp(name, "quit") == 0) {
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    // 先回响应再退出，避免 Dart 侧挂起等待。
    g_autoptr(GError) error = nullptr;
    fl_method_call_respond(method_call, response, &error);
    self->close_to_tray = FALSE;
    if (self->window != nullptr) {
      gtk_widget_destroy(GTK_WIDGET(self->window));
      self->window = nullptr;
    }
    g_application_quit(G_APPLICATION(self));
    return;
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(method_call, response, &error)) {
    g_warning("Failed to respond to method call: %s", error->message);
  }
}

// 关窗拦截：托盘可用且设置开启时隐藏到托盘而非退出。
static gboolean delete_event_cb(GtkWidget* widget,
                                GdkEvent* event,
                                gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  g_message("RelayDrop: delete-event, close_to_tray=%s",
            self->close_to_tray ? "true" : "false");
  if (!self->close_to_tray) {
    return FALSE;  // 默认行为：销毁窗口、退出应用。
  }
  self->needs_view_remap = TRUE;
  gtk_widget_hide(widget);
  g_message("RelayDrop: hidden to tray");
  if (self->channel != nullptr) {
    fl_method_channel_invoke_method(self->channel, "onCloseIntercepted",
                                    nullptr, nullptr, nullptr, nullptr);
  }
  return TRUE;
}

// 拖拽文件到窗口：解析 text/uri-list，本地路径发给 Dart。
static void drag_data_received_cb(GtkWidget* widget,
                                  GdkDragContext* context,
                                  gint x,
                                  gint y,
                                  GtkSelectionData* data,
                                  guint info,
                                  guint time,
                                  gpointer user_data) {
  MyApplication* self = MY_APPLICATION(user_data);
  gboolean success = FALSE;
  g_auto(GStrv) uris = gtk_selection_data_get_uris(data);
  if (uris != nullptr && self->channel != nullptr) {
    g_autoptr(FlValue) paths = fl_value_new_list();
    for (gchar** uri = uris; *uri != nullptr; uri++) {
      g_autofree gchar* path = g_filename_from_uri(*uri, nullptr, nullptr);
      if (path != nullptr) {
        fl_value_append_take(paths, fl_value_new_string(path));
      }
    }
    if (fl_value_get_length(paths) > 0) {
      fl_method_channel_invoke_method(self->channel, "onFilesDropped", paths,
                                      nullptr, nullptr, nullptr);
      success = TRUE;
    }
  }
  gtk_drag_finish(context, success, FALSE, time);
}

static void setup_desktop_integration(MyApplication* self, FlView* view) {
  FlBinaryMessenger* messenger =
      fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  self->channel = fl_method_channel_new(
      messenger, "relaydrop/linux", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(self->channel, method_call_cb,
                                            self, nullptr);

  // 注意：delete-event 不在这里连接，见 my_application_activate
  // 里窗口创建后、FlView 创建前的连接与原因说明。

  static const GtkTargetEntry drop_targets[] = {
      {(gchar*)"text/uri-list", 0, 0},
  };
  gtk_drag_dest_set(GTK_WIDGET(self->window), GTK_DEST_DEFAULT_ALL,
                    drop_targets, G_N_ELEMENTS(drop_targets),
                    GDK_ACTION_COPY);
  g_signal_connect(self->window, "drag-data-received",
                   G_CALLBACK(drag_data_received_cb), self);
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);

  // 单实例：已有窗口时只聚焦（托盘常驻/重复启动场景）。
  if (self->window != nullptr) {
    present_window(self);
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;
  gtk_window_set_default_size(window, 1100, 760);
  gtk_widget_set_size_request(GTK_WIDGET(window), 640, 480);
  gtk_window_set_title(window, "RelayDrop");

  // 关窗拦截必须在创建 FlView 之前连接 delete-event：
  // Flutter 引擎的 FlView 在 realize/挂到窗口时也会给顶层窗口
  // 连接自己的 delete-event 处理（关窗即销毁窗口并退出引擎），
  // 且其返回值会截断信号发射。若等 setup_desktop_integration
  // 再连接（旧代码），我们的处理永远轮不到执行，表现为
  // 「托盘图标在、关窗却直接退出、托盘随之消失」。
  // 先连接则我们先执行：close_to_tray 开时隐藏窗口并返回 TRUE
  // 截断，引擎不感知关窗、进程驻留托盘；关时返回 FALSE，
  // 信号继续传给引擎，走默认退出。
  g_signal_connect(window, "delete-event", G_CALLBACK(delete_event_cb),
                   self);
  // 顶层 map 后触发 FlView remap（托盘恢复黑屏修复）。
  g_signal_connect(window, "map-event", G_CALLBACK(window_map_event_cb),
                   self);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  self->view = view;
  GdkRGBA background_color;
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  setup_desktop_integration(self, view);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);
  for (gchar** arg = self->dart_entrypoint_arguments; arg != nullptr && *arg != nullptr; arg++) {
    if (strcmp(*arg, "--hidden") == 0 || strcmp(*arg, "--silent") == 0) {
      self->start_hidden = TRUE;
    }
  }
  if (self->start_hidden) {
    g_message("RelayDrop: start_hidden=true (--hidden)");
  }

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_object(&self->channel);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {
  self->window = nullptr;
  self->view = nullptr;
  self->channel = nullptr;
  self->close_to_tray = FALSE;
  self->start_hidden = FALSE;
  self->window_shown_once = FALSE;
  self->needs_view_remap = FALSE;
}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file.
  g_set_prgname(APPLICATION_ID);

  // 不带 G_APPLICATION_NON_UNIQUE：单实例，重复启动聚焦已有窗口。
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_DEFAULT_FLAGS, nullptr));
}
