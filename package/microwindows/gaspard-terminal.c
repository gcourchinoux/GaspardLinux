#define _GNU_SOURCE
#include "gaspard-terminal.h"

#include <errno.h>
#include <fcntl.h>
#include <pty.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/select.h>
#include <unistd.h>

enum { COLS = 72, ROWS = 20 };
struct shell_request {
	const char *directory;
	const char *program;
};

static const char terminal_class[] = "GaspardTerminal";

struct terminal {
	int fd;
	int row, column;
	int escape;
	char cells[ROWS][COLS];
};

static void next_row(struct terminal *term)
{
	if (term->row < ROWS - 1) {
		term->row++;
		return;
	}
	memmove(term->cells[0], term->cells[1], (ROWS - 1) * COLS);
	memset(term->cells[ROWS - 1], ' ', COLS);
}

static void terminal_byte(struct terminal *term, unsigned char byte)
{
	if (term->escape == 1) {
		term->escape = byte == '[' ? 2 : 0;
		return;
	}
	if (term->escape == 2) {
		if (byte >= '@' && byte <= '~') {
			if (byte == 'K')
				memset(term->cells[term->row] + term->column, ' ',
					COLS - term->column);
			term->escape = 0;
		}
		return;
	}

	switch (byte) {
	case 27:
		term->escape = 1;
		break;
	case '\r':
		term->column = 0;
		break;
	case '\n':
		next_row(term);
		break;
	case '\b':
		if (term->column)
			term->column--;
		break;
	case '\t':
		term->column = ((term->column / 8) + 1) * 8;
		if (term->column > COLS)
			term->column = COLS;
		break;
	default:
		if (byte < 32 || byte == 127)
			return;
		if (term->column == COLS) {
			term->column = 0;
			next_row(term);
		}
		term->cells[term->row][term->column++] = byte < 128 ? byte : '?';
	}
}

static void close_terminal(HWND window, struct terminal *term)
{
	if (term->fd >= 0) {
		MwUnregisterFdInput(window, term->fd);
		close(term->fd);
		term->fd = -1;
	}
}

static int start_shell(const struct shell_request *request)
{
	struct winsize size = { .ws_row = ROWS, .ws_col = COLS };
	int fd;
	pid_t child = forkpty(&fd, NULL, NULL, &size);

	if (child < 0)
		return -1;
	if (child == 0) {
		/* Keep only the slave PTY and avoid inheriting other sessions. */
		close_range(3, ~0U, 0);
		if (chdir(request->directory))
			chdir("/");
		setenv("TERM", "dumb", 1);
		if (request->program) {
			execl(request->program, request->program, (char *)NULL);
			dprintf(STDERR_FILENO, "%s: %s\n", request->program, strerror(errno));
		} else {
			execl("/bin/sh", "sh", "-i", (char *)NULL);
		}
		_exit(127);
	}
	if (fd >= FD_SETSIZE || fcntl(fd, F_SETFL, O_NONBLOCK) < 0 ||
	    fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
		close(fd);
		return -1;
	}
	return fd;
}

static void terminal_input(struct terminal *term, const char *bytes, size_t count)
{
	if (term->fd >= 0)
		(void)write(term->fd, bytes, count);
}

static LRESULT CALLBACK terminal_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam)
{
	struct terminal *term = (struct terminal *)GetWindowLongPtr(window, GWL_USERDATA);
	PAINTSTRUCT paint;
	RECT area;
	HDC dc;
	TEXTMETRIC metrics;
	char buffer[4096];
	const char *sequence = NULL;
	ssize_t count;

	switch (message) {
	case WM_CREATE: {
		const CREATESTRUCT *create = (const CREATESTRUCT *)lparam;

		term = calloc(1, sizeof(*term));
		if (!term)
			return -1;
		memset(term->cells, ' ', sizeof(term->cells));
		term->fd = start_shell(create->lpCreateParams);
		if (term->fd < 0) {
			free(term);
			return -1;
		}
		SetWindowLongPtr(window, GWL_USERDATA, (LONG_PTR)term);
		MwRegisterFdInput(window, term->fd);
		return 0;
	}
	case WM_FDINPUT:
		if (!term || term->fd < 0)
			return 0;
		count = read(term->fd, buffer, sizeof(buffer));
		if (count <= 0) {
			if (!count || (errno != EAGAIN && errno != EINTR)) {
				close_terminal(window, term);
				SetWindowText(window, "Terminal - session ended");
			}
			return 0;
		}
		for (ssize_t i = 0; i < count; i++)
			terminal_byte(term, buffer[i]);
		InvalidateRect(window, NULL, FALSE);
		return 0;
	case WM_PAINT:
		dc = BeginPaint(window, &paint);
		GetClientRect(window, &area);
		FillRect(dc, &area, GetStockObject(BLACK_BRUSH));
		if (term) {
			SelectObject(dc, GetStockObject(SYSTEM_FIXED_FONT));
			SetTextColor(dc, RGB(232, 236, 226));
			SetBkColor(dc, RGB(0, 0, 0));
			GetTextMetrics(dc, &metrics);
			for (int row = 0; row < ROWS; row++)
				TextOut(dc, 5, 5 + row * metrics.tmHeight, term->cells[row], COLS);
		}
		EndPaint(window, &paint);
		return 0;
	case WM_CHAR:
		if (term && wparam > 0 && wparam < 128) {
			char key = wparam == '\b' ? 127 : (char)wparam;
			terminal_input(term, &key, 1);
		}
		return 0;
	case WM_KEYDOWN:
		if (!term || !(lparam & (1L << 24)))
			break;
		switch (wparam) {
		case VK_UP: sequence = "\033[A"; break;
		case VK_DOWN: sequence = "\033[B"; break;
		case VK_RIGHT: sequence = "\033[C"; break;
		case VK_LEFT: sequence = "\033[D"; break;
		case VK_HOME: sequence = "\033[H"; break;
		case VK_END: sequence = "\033[F"; break;
		case VK_DELETE: sequence = "\033[3~"; break;
		}
		if (sequence)
			terminal_input(term, sequence, strlen(sequence));
		return 0;
	case WM_DESTROY:
		if (term) {
			close_terminal(window, term);
			free(term);
			SetWindowLongPtr(window, GWL_USERDATA, 0);
		}
		return 0;
	}
	return DefWindowProc(window, message, wparam, lparam);
}

int gaspard_terminal_register(HINSTANCE instance)
{
	WNDCLASS class = {0};

	class.lpfnWndProc = terminal_proc;
	class.hInstance = instance;
	class.hbrBackground = GetStockObject(BLACK_BRUSH);
	class.lpszClassName = terminal_class;
	return RegisterClass(&class) != 0;
}

int gaspard_terminal_open(HINSTANCE instance, const char *directory, const char *program)
{
	struct shell_request request = {directory, program};
	static unsigned int serial;
	RECT screen;
	TEXTMETRIC metrics;
	HDC dc = GetDC(NULL);
	int width, height, offset;

	SelectObject(dc, GetStockObject(SYSTEM_FIXED_FONT));
	GetTextMetrics(dc, &metrics);
	ReleaseDC(NULL, dc);
	GetWindowRect(GetDesktopWindow(), &screen);
	width = COLS * metrics.tmAveCharWidth + 18;
	height = ROWS * metrics.tmHeight + 36;
	offset = (serial++ % 6) * 18;
	return CreateWindowEx(0, terminal_class, program ? program : "Terminal GaspardOS",
		WS_VISIBLE | WS_CAPTION | WS_SYSMENU,
		24 + offset, 24 + offset, min(width, screen.right - 24 - offset),
		min(height, screen.bottom - 65 - offset), NULL, NULL,
		instance, &request) != NULL;
}
