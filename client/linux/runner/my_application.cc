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
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

static void present_window(MyApplication* self) {
  if (self->window == nullptr) {
    return;
  }
  gtk_widget_show(GTK_WIDGET(self->window));
  gtk_window_present(self->window);
  if (self->view != nullptr) {
    gtk_widget_grab_focus(GTK_WIDGET(self->view));
  }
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
  gtk_widget_hide(widget);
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
