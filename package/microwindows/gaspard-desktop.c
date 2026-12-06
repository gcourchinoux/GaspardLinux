#define _GNU_SOURCE
#include "gaspard-terminal.h"

#include <fcntl.h>
#include <dirent.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <unistd.h>

enum {
	FILES = 100, DOCUMENT, OPEN, UP, NEW, SAVE, EXIT, TERMINAL,
	COPY, PASTE, REMOVE, NEW_FILE, NEW_FOLDER, RENAME, REFRESH,
	START, EXPLORER, EDITOR, RUN_FILE, SHUTDOWN
};
enum { MAX_DOCUMENT = 256 * 1024 };

static HWND files, folder_label, path_edit, document, battery, item_edit;
static HWND desktop_window, explorer_window, editor_window, start_menu;
static HINSTANCE desktop_instance;
static const char explorer_class[] = "GaspardExplorer";
static const char editor_class[] = "GaspardEditor";
static const char start_class[] = "GaspardStartMenu";

static int open_application(HWND *window, const char *class, const char *title, int x, int y);
static char clipboard[PATH_MAX];
static char folder[PATH_MAX];
static int dirty;

static void error(HWND window, const char *message)
{
	MessageBox(window, message, "GaspardOS", MB_OK | MB_ICONEXCLAMATION);
}

static int discard_changes(HWND window)
{
	return !dirty || MessageBox(window, "Discard unsaved changes?",
		"GaspardOS", MB_YESNO | MB_ICONEXCLAMATION) == IDYES;
}

static void browse(HWND window, const char *path)
{
	char resolved[PATH_MAX];
	struct dirent *entry;
	DIR *directory;

	if (!realpath(path, resolved) || !(directory = opendir(resolved))) {
		error(window, "Cannot open directory.");
		return;
	}

	strcpy(folder, resolved);
	SetWindowText(folder_label, folder);
	SendMessage(files, LB_RESETCONTENT, 0, 0);
	while ((entry = readdir(directory))) {
		if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, ".."))
			continue;
		SendMessage(files, LB_ADDSTRING, 0, (LPARAM)entry->d_name);
	}
	closedir(directory);
}

static int make_path(char path[PATH_MAX], const char *name)
{
	int written;

	if (!*name)
		return 0;
	if (*name == '/')
		written = snprintf(path, PATH_MAX, "%s", name);
	else
		written = snprintf(path, PATH_MAX, "%s/%s", folder, name);
	return written >= 0 && written < PATH_MAX;
}

static int selected_path(char path[PATH_MAX])
{
	char name[NAME_MAX + 1];
	LRESULT index = SendMessage(files, LB_GETCURSEL, 0, 0);
	LRESULT length;

	if (index == LB_ERR)
		return 0;
	length = SendMessage(files, LB_GETTEXTLEN, index, 0);
	if (length < 0 || length > NAME_MAX)
		return 0;
	SendMessage(files, LB_GETTEXT, index, (LPARAM)name);
	return make_path(path, name);
}

static int entered_path(char path[PATH_MAX])
{
	char name[(NAME_MAX + 1) * 4] = {0};

	SendMessage(item_edit, WM_GETTEXT, NAME_MAX + 1, (LPARAM)name);
	return *name && strlen(name) <= NAME_MAX && !strchr(name, '/') &&
		strcmp(name, ".") && strcmp(name, "..") && make_path(path, name);
}

static void file_error(HWND window)
{
	error(window, strerror(errno));
}

static int run_file_command(const char *program, char *const arguments[])
{
	int status;
	pid_t result, child = fork();

	if (child < 0)
		return 0;
	if (!child) {
		close_range(3, ~0U, 0);
		execv(program, arguments);
		_exit(127);
	}
	do {
		result = waitpid(child, &status, 0);
	} while (result < 0 && errno == EINTR);
	return result == child && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

static void paste_file(HWND window)
{
	char target[PATH_MAX], temporary[PATH_MAX], staged[PATH_MAX];
	char *name = strrchr(clipboard, '/');
	struct stat info;
	size_t source_length = strlen(clipboard);

	if (!name || !make_path(target, name + 1)) {
		error(window, "Copy a file or folder first.");
		return;
	}
	if (lstat(clipboard, &info)) {
		file_error(window);
		return;
	}
	if (S_ISDIR(info.st_mode) && !strncmp(folder, clipboard, source_length) &&
	    (!folder[source_length] || folder[source_length] == '/')) {
		error(window, "Cannot copy a folder into itself.");
		return;
	}
	if (!S_ISREG(info.st_mode) && !S_ISDIR(info.st_mode) && !S_ISLNK(info.st_mode)) {
		error(window, "Select a file, folder or symbolic link.");
		return;
	}
	if (lstat(target, &info) == 0) {
		error(window, "An item with that name already exists.");
		return;
	}
	if (snprintf(temporary, sizeof(temporary), "%s/.gaspard-copy-XXXXXX", folder) >= PATH_MAX ||
	    strlen(temporary) + sizeof("/item") > sizeof(staged)) {
		error(window, "The destination path is too long.");
		return;
	}
	if (!mkdtemp(temporary)) {
		file_error(window);
		return;
	}
	snprintf(staged, sizeof(staged), "%s/item", temporary);
	char *copy[] = {"cp", "-a", "--", clipboard, staged, NULL};
	char *cleanup[] = {"rm", "-r", "--", temporary, NULL};

	if (!run_file_command("/bin/cp", copy)) {
		error(window, "Could not copy the selected item.");
	} else if (renameat2(AT_FDCWD, staged, AT_FDCWD, target, RENAME_NOREPLACE)) {
		file_error(window);
	}
	if (rmdir(temporary) && !run_file_command("/bin/rm", cleanup))
		error(window, "Could not remove the temporary copy.");
	browse(window, folder);
}

static void change_file(HWND window, int action)
{
	char path[PATH_MAX], destination[PATH_MAX];
	struct stat info;
	int result, fd;

	if (action == RENAME || action == REMOVE || action == COPY) {
		if (!selected_path(path)) {
			error(window, "Select a file or folder first.");
			return;
		}
	}
	switch (action) {
	case COPY:
		strcpy(clipboard, path);
		return;
	case PASTE:
		paste_file(window);
		return;
	case REMOVE:
		if (MessageBox(window, "Delete the selected item?", "GaspardOS",
			       MB_YESNO | MB_ICONEXCLAMATION) != IDYES)
			return;
		result = lstat(path, &info);
		if (!result)
			result = S_ISDIR(info.st_mode) ? rmdir(path) : unlink(path);
		break;
	default:
		if (!entered_path(destination)) {
			error(window, "Enter a file or folder name in the Name field.");
			return;
		}
		if (action == RENAME) {
			result = renameat2(AT_FDCWD, path, AT_FDCWD, destination, RENAME_NOREPLACE);
		} else if (action == NEW_FOLDER) {
			result = mkdir(destination, 0777);
		} else {
			fd = open(destination, O_WRONLY | O_CREAT | O_EXCL, 0666);
			result = fd < 0 ? -1 : close(fd);
		}
		break;
	}
	if (result)
		file_error(window);
	else
		browse(window, folder);
}

static void open_selected(HWND window)
{
	char path[PATH_MAX], resolved[PATH_MAX];
	struct stat info;
	FILE *stream;
	char *text;
	size_t read_bytes;
	int valid;

	if (!selected_path(path))
		return;
	if (!realpath(path, resolved) || stat(resolved, &info)) {
		error(window, "Cannot read this path.");
		return;
	}
	if (S_ISDIR(info.st_mode)) {
		browse(window, resolved);
		return;
	}
	if (!S_ISREG(info.st_mode) || info.st_size > MAX_DOCUMENT) {
		error(window, "Select a regular text file of at most 256 KiB.");
		return;
	}
	if (!discard_changes(window))
		return;
	if (!open_application(&editor_window, editor_class, "Text Editor", 130, 62)) {
		error(window, "Could not open the editor.");
		return;
	}

	text = malloc(MAX_DOCUMENT + 1);
	stream = fopen(resolved, "rb");
	if (!stream || !text) {
		if (stream)
			fclose(stream);
		free(text);
		error(window, "Cannot open the file.");
		return;
	}
	read_bytes = fread(text, 1, MAX_DOCUMENT + 1, stream);
	valid = !ferror(stream) && read_bytes <= MAX_DOCUMENT &&
		!memchr(text, '\0', read_bytes);
	fclose(stream);
	if (valid) {
		text[read_bytes] = '\0';
		SetWindowText(document, text);
		SetWindowText(path_edit, resolved);
		dirty = 0;
		SetFocus(document);
	} else {
		error(window, "Cannot read this text file or it exceeds 256 KiB.");
	}
	free(text);
}

static void save_document(HWND window)
{
	char name[PATH_MAX * 4], path[PATH_MAX], temporary[PATH_MAX];
	char resolved[PATH_MAX];
	char *text;
	struct stat info;
	int exists, length, fd, saved;
	FILE *stream;

	memset(name, 0, sizeof(name));
	SendMessage(path_edit, WM_GETTEXT, PATH_MAX, (LPARAM)name);
	if (!make_path(path, name)) {
		error(window, "Enter a file path in the Save as field.");
		return;
	}
	exists = lstat(path, &info) == 0;
	if (exists) {
		if (!realpath(path, resolved) || stat(resolved, &info) || !S_ISREG(info.st_mode)) {
			error(window, "The destination must be a regular file.");
			return;
		}
		strcpy(path, resolved);
		if (MessageBox(window, "Overwrite the existing file?", "GaspardOS",
			       MB_YESNO | MB_ICONEXCLAMATION) != IDYES)
			return;
	}
	if (snprintf(temporary, sizeof(temporary), "%s.gaspard-XXXXXX", path) >= PATH_MAX) {
		error(window, "The file path is too long.");
		return;
	}

	length = SendMessage(document, WM_GETTEXTLENGTH, 0, 0);
	if (length < 0 || length > MAX_DOCUMENT) {
		error(window, "The document exceeds 256 KiB.");
		return;
	}
	text = calloc((size_t)length * 4 + 1, 1);
	if (!text) {
		error(window, "Out of memory.");
		return;
	}
	SendMessage(document, WM_GETTEXT, length, (LPARAM)text);
	if (strlen(text) > MAX_DOCUMENT) {
		free(text);
		error(window, "The document exceeds 256 KiB.");
		return;
	}

	fd = mkstemp(temporary);
	if (fd < 0) {
		free(text);
		error(window, "Cannot create the temporary file.");
		return;
	}
	stream = fdopen(fd, "wb");
	saved = stream && (!exists ||
		(fchown(fd, info.st_uid, info.st_gid) == 0 && fchmod(fd, info.st_mode & 0777) == 0)) &&
		fputs(text, stream) != EOF && fflush(stream) == 0 && fsync(fd) == 0;
	if (stream) {
		if (fclose(stream))
			saved = 0;
	} else {
		close(fd);
	}
	free(text);
	if (!saved || rename(temporary, path)) {
		unlink(temporary);
		error(window, "Could not save the file.");
		return;
	}
	SetWindowText(path_edit, path);
	dirty = 0;
	if (explorer_window)
		browse(explorer_window, folder);
}

static int read_supply(const char *device, const char *property, char *value, size_t size)
{
	char path[PATH_MAX];
	FILE *stream;
	int ok;

	snprintf(path, sizeof(path), "/sys/class/power_supply/%s/%s", device, property);
	stream = fopen(path, "r");
	if (!stream)
		return 0;
	ok = fgets(value, size, stream) != NULL;
	fclose(stream);
	if (ok)
		value[strcspn(value, "\r\n")] = '\0';
	return ok;
}

static void refresh_battery(void)
{
	DIR *supplies = opendir("/sys/class/power_supply");
	struct dirent *entry;
	char label[320] = "";
	char type[32], capacity[32], status[32];
	int percentage;

	if (supplies) {
		while ((entry = readdir(supplies))) {
			if (!read_supply(entry->d_name, "type", type, sizeof(type)) ||
			    strcmp(type, "Battery"))
				continue;
			if (read_supply(entry->d_name, "present", type, sizeof(type)) &&
			    !strcmp(type, "0"))
				continue;
			if (!read_supply(entry->d_name, "status", status, sizeof(status)))
				strcpy(status, "status unavailable");
			if (read_supply(entry->d_name, "capacity", capacity, sizeof(capacity)) &&
			    sscanf(capacity, "%d", &percentage) == 1 &&
			    percentage >= 0 && percentage <= 100) {
				snprintf(label, sizeof(label), "Battery %s: %d%% (%s)",
					entry->d_name, percentage, status);
				break;
			}
			snprintf(label, sizeof(label), "Battery %s: %s", entry->d_name, status);
		}
		closedir(supplies);
	}
	SetWindowText(battery, label);
	ShowWindow(battery, *label ? SW_SHOW : SW_HIDE);
}

static HWND control(HWND parent, const char *class, const char *label, DWORD style,
		   int x, int y, int width, int height, int id)
{
	return CreateWindowEx(0, class, label, WS_CHILD | WS_VISIBLE | style,
		x, y, width, height, parent, (HMENU)(LONG_PTR)id, NULL, NULL);
}

static void run_selected(HWND window)
{
	char path[PATH_MAX];
	struct stat info;

	if (!selected_path(path) || stat(path, &info) ||
	    !S_ISREG(info.st_mode) || access(path, X_OK)) {
		error(window, "Select an executable file.");
		return;
	}
	if (!gaspard_terminal_open(desktop_instance, folder, path))
		error(window, "Could not launch the application. Check /dev/pts.");
}

static LRESULT CALLBACK explorer_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
	RECT area;

	switch (message) {
	case WM_CREATE:
		GetClientRect(window, &area);
		control(window, "BUTTON", "Up", 0, 12, 8, 39, 23, UP);
		control(window, "BUTTON", "Open", 0, 53, 8, 45, 23, OPEN);
		control(window, "BUTTON", "Run", 0, 100, 8, 43, 23, RUN_FILE);
		control(window, "BUTTON", "Copy", 0, 145, 8, 45, 23, COPY);
		control(window, "BUTTON", "Paste", 0, 192, 8, 47, 23, PASTE);
		control(window, "BUTTON", "Delete", 0, 241, 8, 53, 23, REMOVE);
		control(window, "BUTTON", "Refresh", 0, 296, 8, 59, 23, REFRESH);
		control(window, "BUTTON", "New file", 0, 12, 35, 58, 23, NEW_FILE);
		control(window, "BUTTON", "New folder", 0, 72, 35, 78, 23, NEW_FOLDER);
		control(window, "BUTTON", "Rename", 0, 152, 35, 63, 23, RENAME);
		control(window, "STATIC", "Name", SS_LEFT, 12, 65, 40, 20, 0);
		item_edit = control(window, "EDIT", "", WS_BORDER | ES_AUTOHSCROLL,
			55, 62, area.right - 67, 23, 0);
		folder_label = control(window, "STATIC", "", SS_LEFT, 12, 89, area.right - 24, 20, 0);
		files = control(window, "LISTBOX", "", WS_BORDER | WS_VSCROLL |
			LBS_NOTIFY | LBS_SORT, 12, 111, area.right - 24, area.bottom - 123, FILES);
		if (!files || !folder_label || !item_edit)
			return -1;
		browse(window, folder);
		return 0;
	case WM_COMMAND:
		switch (LOWORD(wparam)) {
		case FILES:
			if (HIWORD(wparam) == LBN_DBLCLK)
				open_selected(window);
			break;
		case UP: {
			char parent[PATH_MAX];

			if (make_path(parent, ".."))
				browse(window, parent);
			break;
		}
		case COPY: case PASTE: case REMOVE: case NEW_FILE: case NEW_FOLDER: case RENAME:
			change_file(window, LOWORD(wparam));
			break;
		case REFRESH:
			browse(window, folder);
			break;
		case OPEN:
			open_selected(window);
			break;
		case RUN_FILE:
			run_selected(window);
			break;
		}
		return 0;
	case WM_DESTROY:
		explorer_window = NULL;
		return 0;
	}
	return DefWindowProc(window, message, wparam, lparam);
}

static LRESULT CALLBACK editor_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
	RECT area;

	switch (message) {
	case WM_CREATE:
		GetClientRect(window, &area);
		control(window, "BUTTON", "New", 0, 12, 8, 55, 23, NEW);
		control(window, "BUTTON", "Save", 0, 71, 8, 55, 23, SAVE);
		control(window, "STATIC", "Save as", SS_LEFT, 12, 42, 52, 20, 0);
		path_edit = control(window, "EDIT", "", WS_BORDER | ES_AUTOHSCROLL,
			69, 38, area.right - 81, 23, 0);
		document = control(window, "EDIT", "", WS_BORDER | WS_VSCROLL | WS_HSCROLL |
			ES_MULTILINE | ES_WANTRETURN | ES_AUTOVSCROLL | ES_AUTOHSCROLL,
			12, 67, area.right - 24, area.bottom - 79, DOCUMENT);
		if (!path_edit || !document)
			return -1;
		SendMessage(path_edit, EM_LIMITTEXT, PATH_MAX - 1, 0);
		SendMessage(document, EM_LIMITTEXT, MAX_DOCUMENT, 0);
		SendMessage(document, WM_SETFONT, (WPARAM)GetStockObject(SYSTEM_FIXED_FONT), 1);
		return 0;
	case WM_KEYDOWN:
		if (wparam == VK_TAB && GetFocus() == document) {
			for (int space = 0; space < 4; space++)
				SendMessage(document, WM_CHAR, ' ', 0);
			return 0;
		}
		break;
	case WM_COMMAND:
		switch (LOWORD(wparam)) {
		case DOCUMENT:
			if (HIWORD(wparam) == EN_CHANGE)
				dirty = 1;
			break;
		case NEW:
			if (discard_changes(window)) {
				SetWindowText(document, "");
				SetWindowText(path_edit, "");
				dirty = 0;
				SetFocus(document);
			}
			break;
		case SAVE:
			save_document(window);
			break;
		}
		return 0;
	case WM_CLOSE:
		if (discard_changes(window))
			DestroyWindow(window);
		return 0;
	case WM_DESTROY:
		editor_window = NULL;
		dirty = 0;
		return 0;
	}
	return DefWindowProc(window, message, wparam, lparam);
}

static int open_application(HWND *window, const char *class, const char *title, int x, int y)
{
	RECT screen;

	if (*window) {
		ShowWindow(*window, SW_SHOW);
		SetForegroundWindow(*window);
		return 1;
	}
	GetWindowRect(GetDesktopWindow(), &screen);
	*window = CreateWindowEx(0, class, title, WS_VISIBLE | WS_CAPTION | WS_SYSMENU,
		x, y, min(630, screen.right - x - 8), min(465, screen.bottom - y - 45),
		NULL, NULL, desktop_instance, NULL);
	return *window != NULL;
}

static LRESULT CALLBACK start_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
	switch (message) {
	case WM_CREATE:
		control(window, "BUTTON", "File Explorer", 0, 4, 4, 180, 26, EXPLORER);
		control(window, "BUTTON", "Text Editor", 0, 4, 32, 180, 26, EDITOR);
		control(window, "BUTTON", "Terminal", 0, 4, 60, 180, 26, TERMINAL);
		control(window, "BUTTON", "Shut Down", 0, 4, 92, 180, 26, SHUTDOWN);
		control(window, "BUTTON", "Exit Desktop", 0, 4, 120, 180, 26, EXIT);
		return 0;
	case WM_COMMAND:
		ShowWindow(window, SW_HIDE);
		SendMessage(desktop_window, WM_COMMAND, LOWORD(wparam), 0);
		return 0;
	case WM_KEYDOWN:
		if (wparam == VK_ESCAPE) {
			ShowWindow(window, SW_HIDE);
			return 0;
		}
		break;
	}
	return DefWindowProc(window, message, wparam, lparam);
}

static void power_off(HWND window)
{
	char *const command[] = {"poweroff", NULL};

	if (geteuid() != 0) {
		error(window, "Shutting down requires root privileges.");
		return;
	}
	if (MessageBox(window, "Shut down the computer?", "GaspardOS",
		       MB_YESNO | MB_ICONEXCLAMATION) == IDYES &&
	    discard_changes(window) && !run_file_command("/sbin/poweroff", command))
		error(window, "Could not shut down the computer.");
}

static LRESULT CALLBACK desktop_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
	RECT area;

	switch (message) {
	case WM_CREATE:
		GetClientRect(window, &area);
		control(window, "BUTTON", "Start", 0, 7, area.bottom - 28, 80, 23, START);
		battery = control(window, "STATIC", "", SS_LEFT, 94, area.bottom - 25,
			area.right - 100, 20, 0);
		if (!battery)
			return -1;
		refresh_battery();
		SetTimer(window, 1, 1000, NULL);
		return 0;
	case WM_TIMER:
		while (waitpid(-1, NULL, WNOHANG) > 0)
			;
		refresh_battery();
		return 0;
	case WM_COMMAND:
		switch (LOWORD(wparam)) {
		case START:
			if (IsWindowVisible(start_menu)) {
				ShowWindow(start_menu, SW_HIDE);
			} else {
				ShowWindow(start_menu, SW_SHOW);
				SetForegroundWindow(start_menu);
			}
			break;
		case EXPLORER:
			if (!open_application(&explorer_window, explorer_class, "File Explorer", 24, 28))
				error(window, "Could not open the file explorer.");
			break;
		case EDITOR:
			if (!open_application(&editor_window, editor_class, "Text Editor", 130, 62))
				error(window, "Could not open the editor.");
			break;
		case TERMINAL:
			if (!gaspard_terminal_open(desktop_instance, folder, NULL))
				error(window, "Could not open a shell. Check /dev/pts.");
			break;
		case SHUTDOWN:
			power_off(window);
			break;
		case EXIT:
			SendMessage(window, WM_CLOSE, 0, 0);
			break;
		}
		return 0;
	case WM_CLOSE:
		if (discard_changes(window))
			DestroyWindow(window);
		return 0;
	case WM_DESTROY:
		KillTimer(window, 1);
		PostQuitMessage(0);
		return 0;
	}
	return DefWindowProc(window, message, wparam, lparam);
}

static int register_window(const char *name, WNDPROC procedure)
{
	WNDCLASS class = {0};

	class.style = CS_DBLCLKS;
	class.lpfnWndProc = procedure;
	class.hInstance = desktop_instance;
	class.hbrBackground = GetStockObject(LTGRAY_BRUSH);
	class.lpszClassName = name;
	return RegisterClass(&class) != 0;
}

int WINAPI WinMain(HINSTANCE instance, HINSTANCE previous, LPSTR command, int show)
{
	const char desktop_class[] = "GaspardDesktop";
	RECT screen;
	MSG message;

	(void)previous;
	(void)command;
	desktop_instance = instance;
	MwInitializeDialogs(instance);
	if (!getcwd(folder, sizeof(folder)))
		strcpy(folder, "/");
	if (!gaspard_terminal_register(instance) ||
	    !register_window(desktop_class, desktop_proc) ||
	    !register_window(explorer_class, explorer_proc) ||
	    !register_window(editor_class, editor_proc) ||
	    !register_window(start_class, start_proc))
		return 1;
	GetWindowRect(GetDesktopWindow(), &screen);
	desktop_window = CreateWindowEx(0, desktop_class, "GaspardOS",
		WS_VISIBLE, 0, screen.bottom - 34, screen.right, 34,
		NULL, NULL, instance, NULL);
	if (!desktop_window)
		return 1;
	start_menu = CreateWindowEx(0, start_class, "Start", WS_POPUP | WS_BORDER,
		7, screen.bottom - 190, 192, 155, NULL, NULL, instance, NULL);
	if (!start_menu)
		return 1;
	ShowWindow(desktop_window, show);
	PostMessage(desktop_window, WM_COMMAND, TERMINAL, 0);
	while (GetMessage(&message, NULL, 0, 0)) {
		TranslateMessage(&message);
		DispatchMessage(&message);
	}
	return 0;
}
