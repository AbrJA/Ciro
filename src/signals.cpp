#include <Rcpp.h>
#include <csignal>

namespace {

volatile std::sig_atomic_t ciro_shutdown_requested_flag = 0;
using SignalHandler = void (*)(int);
SignalHandler previous_sigint = SIG_DFL;
SignalHandler previous_sigterm = SIG_DFL;
bool handlers_installed = false;

void ciro_shutdown_signal_handler(int sig) {
  (void)sig;
  ciro_shutdown_requested_flag = 1;
}

} // namespace

// Installs lightweight SIGTERM/SIGINT handlers that only set an atomic flag.
// The server event loop polls the flag and performs a graceful drain.
// [[Rcpp::export(rng = false)]]
void cpp_install_shutdown_handler() {
  if (handlers_installed) {
    return;
  }
  ciro_shutdown_requested_flag = 0;
  previous_sigint = std::signal(SIGINT, ciro_shutdown_signal_handler);
  previous_sigterm = std::signal(SIGTERM, ciro_shutdown_signal_handler);
  handlers_installed = true;
  return;
}

// Restores the previous signal handlers (used on exit/tests).
// [[Rcpp::export(rng = false)]]
void cpp_uninstall_shutdown_handler() {
  if (!handlers_installed) {
    return;
  }
  std::signal(SIGINT, previous_sigint);
  std::signal(SIGTERM, previous_sigterm);
  handlers_installed = false;
  return;
}

// [[Rcpp::export(rng = false)]]
bool cpp_shutdown_requested() {
  return ciro_shutdown_requested_flag != 0;
}
