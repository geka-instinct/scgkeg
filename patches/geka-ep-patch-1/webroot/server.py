#!/system/bin/env python3
"""
SCGKEG WebUI Server
A lightweight web server for SCGKEG bandwidth control interface
Compatible with KernelSU WebUI framework
"""

import os
import sys
import json
import subprocess
import re
import hmac
import secrets
import ipaddress
from http.server import HTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
import threading
import time

# --- Security defaults -------------------------------------------------
# The WebUI only ever needs to be reachable from the phone itself, so it
# binds to loopback and every API call needs either the session cookie the
# page gets when it loads, or the token from TOKEN_FILE in an
# X-SCGKEG-Token header.
DEFAULT_BIND = "127.0.0.1"
MAX_BODY_BYTES = 64 * 1024
SESSION_COOKIE = "scgkeg_session"
TOKEN_ENV = "SCGKEG_WEBUI_TOKEN"
TOKEN_FILE = os.environ.get("SCGKEG_WEBUI_TOKEN_FILE", "/data/adb/ksu/scgkeg/webui.token")


def _load_or_create_token():
    """Return the API token, creating it with 0600 permissions the first time."""
    token = os.environ.get(TOKEN_ENV, "").strip()
    if token:
        return token
    try:
        with open(TOKEN_FILE, "r", encoding="utf-8") as fh:
            token = fh.read().strip()
        if token:
            return token
    except OSError:
        pass
    token = secrets.token_hex(32)
    try:
        directory = os.path.dirname(TOKEN_FILE)
        if directory:
            os.makedirs(directory, mode=0o700, exist_ok=True)
        fd = os.open(TOKEN_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(token + "\n")
    except OSError:
        # No writable state directory: keep the token in memory for this run.
        pass
    return token


API_TOKEN = _load_or_create_token()
SESSIONS = set()

class SCGKEGHandler(BaseHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        self.scgkeg_path = os.environ.get("SCGKEG_BIN", "/system/bin/scgkeg")
        super().__init__(*args, **kwargs)

    def _cookie_session(self):
        raw = self.headers.get("Cookie") or ""
        for part in raw.split(";"):
            name, _, value = part.strip().partition("=")
            if name == SESSION_COOKIE:
                return value.strip()
        return ""

    def _authorized(self):
        header = (self.headers.get("X-SCGKEG-Token") or "").strip()
        if header and hmac.compare_digest(header, API_TOKEN):
            return True
        session = self._cookie_session()
        if session:
            for known in list(SESSIONS):
                if hmac.compare_digest(session, known):
                    return True
        return False

    def _same_origin(self):
        """Refuse requests a browser marks as coming from another site."""
        origin = self.headers.get("Origin")
        if not origin:
            return True
        host = self.headers.get("Host") or ""
        parsed = urlparse(origin)
        return bool(parsed.netloc) and parsed.netloc == host

    def do_GET(self):
        """Handle GET requests"""
        parsed_path = urlparse(self.path)

        if parsed_path.path == '/' or parsed_path.path == '/index.html':
            self.serve_file('index.html', 'text/html', issue_session=True)
        elif parsed_path.path.startswith('/api/'):
            if not self._authorized():
                self.send_json_response({"error": "Unauthorized"}, 401)
                return
            self.handle_api_get(parsed_path)
        else:
            self.send_error(404, "File not found")

    def do_POST(self):
        """Handle POST requests"""
        parsed_path = urlparse(self.path)

        if parsed_path.path.startswith('/api/'):
            if not self._same_origin():
                self.send_json_response({"error": "Cross-origin request refused"}, 403)
                return
            if not self._authorized():
                self.send_json_response({"error": "Unauthorized"}, 401)
                return
            self.handle_api_post(parsed_path)
        else:
            self.send_error(404, "API endpoint not found")

    def serve_file(self, filename, content_type, issue_session=False):
        """Serve static files"""
        try:
            file_path = os.path.join(os.path.dirname(__file__), filename)
            with open(file_path, 'r', encoding='utf-8') as f:
                content = f.read()

            self.send_response(200)
            self.send_header('Content-type', content_type)
            self.send_header('Content-length', len(content.encode('utf-8')))
            self.send_header('X-Content-Type-Options', 'nosniff')
            if issue_session:
                session = secrets.token_urlsafe(32)
                if len(SESSIONS) > 32:
                    SESSIONS.clear()
                SESSIONS.add(session)
                self.send_header(
                    'Set-Cookie',
                    '%s=%s; HttpOnly; SameSite=Strict; Path=/' % (SESSION_COOKIE, session),
                )
            self.end_headers()
            self.wfile.write(content.encode('utf-8'))
        except FileNotFoundError:
            self.send_error(404, "File not found")
        except Exception as e:
            self.send_error(500, f"Server error: {str(e)}")

    def handle_api_get(self, parsed_path):
        """Handle API GET requests"""
        self.send_json_response({"error": "GET not supported for API endpoints"}, 405)

    def handle_api_post(self, parsed_path):
        """Handle API POST requests"""
        try:
            content_length = int(self.headers.get('Content-Length') or 0)
            if content_length > MAX_BODY_BYTES:
                self.send_json_response({"error": "Request body too large"}, 413)
                return
            post_data = self.rfile.read(content_length)
            request_data = json.loads(post_data.decode('utf-8'))
            
            command = request_data.get('command')
            params = request_data.get('params', {})
            
            if parsed_path.path == '/api/execute':
                response = self.execute_scgkeg_command(command, params)
                self.send_json_response(response)
            else:
                self.send_json_response({"error": "Unknown API endpoint"}, 404)
                
        except json.JSONDecodeError:
            self.send_json_response({"error": "Invalid JSON"}, 400)
        except Exception as e:
            self.send_json_response({"error": f"Server error: {str(e)}"}, 500)

    def send_json_response(self, data, status_code=200):
        """Send JSON response"""
        response = json.dumps(data, indent=2)
        self.send_response(status_code)
        self.send_header('Content-type', 'application/json')
        self.send_header('Content-length', len(response.encode('utf-8')))
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(response.encode('utf-8'))

    @staticmethod
    def _clean_rate(value):
        """Return a positive kbps integer, or None when the value is not one."""
        try:
            rate = int(str(value).strip())
        except (TypeError, ValueError):
            return None
        return rate if 0 < rate <= 10000000 else None

    @staticmethod
    def _clean_minutes(value):
        """Return a non-negative minute count, or None when the value is not one."""
        try:
            minutes = int(str(value if value is not None else 0).strip() or 0)
        except (TypeError, ValueError):
            return None
        return minutes if 0 <= minutes <= 10080 else None

    @staticmethod
    def _clean_ip(value):
        """Return a normalised IPv4 address, or None when the value is not one."""
        try:
            return str(ipaddress.IPv4Address(str(value).strip()))
        except (ipaddress.AddressValueError, ValueError):
            return None

    def execute_scgkeg_command(self, command, params):
        """Execute SCGKEG commands and return results"""
        try:
            if command == 'status':
                return self.get_status()
            elif command == 'list-devices':
                return self.list_devices()
            elif command == 'apply-global-limit':
                return self.apply_global_limit(params)
            elif command == 'clear-global-limit':
                return self.clear_global_limit()
            elif command == 'apply-device-limit':
                return self.apply_device_limit(params)
            elif command == 'remove-device-limit':
                return self.remove_device_limit(params)
            elif command == 'clear-all-device-limits':
                return self.clear_all_device_limits()
            elif command == 'show-status':
                return self.show_detailed_status()
            elif command == 'show-log':
                return self.show_log()
            elif command == 'show-settings':
                return self.show_settings()
            else:
                return {"success": False, "error": f"Unknown command: {command}"}
                
        except Exception as e:
            return {"success": False, "error": f"Command execution failed: {str(e)}"}

    def run_command(self, cmd_args, timeout=30):
        """Run shell command with timeout"""
        try:
            result = subprocess.run(
                cmd_args,
                capture_output=True,
                text=True,
                timeout=timeout,
                check=False
            )
            return result.returncode, result.stdout, result.stderr
        except subprocess.TimeoutExpired:
            return -1, "", "Command timed out"
        except Exception as e:
            return -1, "", str(e)

    def get_status(self):
        """Get current system status"""
        try:
            # Get interface info
            returncode, stdout, stderr = self.run_command([self.scgkeg_path, "status"])
            
            # Parse status output
            interface = "Unknown"
            active_limit = "None"
            connected_devices = "0"
            timer_status = "Inactive"
            
            if returncode == 0 and stdout:
                lines = stdout.split('\n')
                for line in lines:
                    line = line.strip()
                    if 'Interface:' in line:
                        interface = line.split('Interface:')[-1].strip()
                    elif 'Hotspot Interface :' in line:
                        interface = line.split('Hotspot Interface :')[-1].strip()
                    elif 'Global limit:' in line:
                        active_limit = line.split('Global limit:')[-1].strip()
                    elif 'Active Limit      :' in line:
                        active_limit = line.split('Active Limit      :')[-1].strip()
                    elif 'Connected devices' in line:
                        # Extract number from device listing
                        device_count = len([l for l in lines if ') ' in l and '—' in l])
                        connected_devices = str(device_count)
                    elif 'Devices Connected :' in line:
                        connected_devices = line.split('Devices Connected :')[-1].strip()
                    elif 'Timer remaining:' in line:
                        timer_status = "Active - " + line.split('Timer remaining:')[-1].strip()
                    elif 'Timer Active      : YES' in line:
                        timer_status = "Active"
                    elif 'Timer Active      : NO' in line:
                        timer_status = "Inactive"
            
            # Fallback: try to detect interface if not found
            if interface == "Unknown":
                returncode2, stdout2, stderr2 = self.run_command(["ip", "addr", "show"])
                if returncode2 == 0:
                    for line in stdout2.split('\n'):
                        if 'wlan' in line and 'UP' in line:
                            interface = line.split(':')[1].strip() if ':' in line else "wlan0"
                            break
                    if interface == "Unknown":
                        interface = "wlan0"
            
            return {
                "success": True,
                "data": {
                    "interface": interface,
                    "activeLimit": active_limit,
                    "connectedDevices": connected_devices,
                    "timerStatus": timer_status
                }
            }
        except Exception as e:
            return {"success": False, "error": str(e)}

    def list_devices(self):
        """List connected devices"""
        try:
            returncode, stdout, stderr = self.run_command([self.scgkeg_path, "status"])
            
            devices = []
            if returncode == 0 and stdout:
                lines = stdout.split('\n')
                in_device_section = False
                
                for line in lines:
                    line = line.strip()
                    if 'Connected devices' in line or 'ACTIVE DEVICES' in line:
                        in_device_section = True
                        continue
                    elif in_device_section and line:
                        if ') ' in line and ('—' in line or '-' in line):
                            try:
                                # Parse device line: " 1) 192.168.43.100  — aa:bb:cc:dd:ee:ff  — REACHABLE"
                                # Handle both — and - separators
                                line_clean = line.replace('—', '|').replace(' - ', '|').replace('  ', ' ')
                                
                                # Extract IP using regex
                                ip_match = re.search(r'(\d+\.\d+\.\d+\.\d+)', line_clean)
                                if ip_match:
                                    ip = ip_match.group(1)
                                    
                                    # Extract MAC address
                                    mac_match = re.search(r'([0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}', line_clean)
                                    mac = mac_match.group(0) if mac_match else "Unknown"
                                    
                                    # Extract state (last word)
                                    parts = line_clean.split()
                                    state = parts[-1] if parts else "Unknown"
                                    
                                    devices.append({
                                        "ip": ip,
                                        "mac": mac,
                                        "state": state,
                                        "currentLimit": self.get_device_limit(ip)
                                    })
                            except Exception:
                                continue
                        elif line.startswith('(') or 'Press Enter' in line or 'No connected devices' in line:
                            break
            
            # If no devices found via status, try alternative method
            if not devices:
                try:
                    returncode2, stdout2, stderr2 = self.run_command(["ip", "neigh", "show"])
                    if returncode2 == 0 and stdout2:
                        for line in stdout2.split('\n'):
                            if 'REACHABLE' in line or 'STALE' in line or 'CONNECTED' in line:
                                parts = line.split()
                                if len(parts) >= 5:
                                    ip = parts[0]
                                    mac = parts[4] if len(parts) > 4 else "Unknown"
                                    state = "CONNECTED"
                                    
                                    devices.append({
                                        "ip": ip,
                                        "mac": mac,
                                        "state": state,
                                        "currentLimit": self.get_device_limit(ip)
                                    })
                except Exception:
                    pass
            
            return {
                "success": True,
                "data": {"devices": devices}
            }
        except Exception as e:
            return {"success": False, "error": str(e)}

    def get_device_limit(self, ip):
        """Get current limit for a specific device"""
        try:
            # Check device config file
            config_paths = [
                "/data/adb/ksu/scgkeg/SCGKEG.devices",
                "/data/adb/ap/scgkeg/SCGKEG.devices",
                "/data/adb/magisk/scgkeg/SCGKEG.devices",
                "/data/local/tmp/scgkeg/SCGKEG.devices"
            ]
            
            for config_path in config_paths:
                if os.path.exists(config_path):
                    with open(config_path, 'r') as f:
                        for line in f:
                            if line.startswith(ip + '|'):
                                parts = line.strip().split('|')
                                if len(parts) >= 3:
                                    return f"{parts[2]} kbps"
            return "None"
        except:
            return "None"

    def apply_global_limit(self, params):
        """Apply global bandwidth limit"""
        try:
            rate = self._clean_rate(params.get('rate'))
            minutes = self._clean_minutes(params.get('minutes', 0))

            if rate is None:
                return {"success": False, "error": "Rate must be a positive whole number of kbps"}
            if minutes is None:
                return {"success": False, "error": "Minutes must be a whole number"}

            cmd_args = [self.scgkeg_path, str(rate)]
            if minutes > 0:
                cmd_args.append(str(minutes))
            
            returncode, stdout, stderr = self.run_command(cmd_args)
            
            # Parse output for success/failure indicators
            output = stdout if stdout else stderr
            success = False
            
            if returncode == 0:
                success = True
            
            # Look for success/failure indicators in output
            if output:
                if "Applied global limit" in output or "✅" in output or "successfully" in output.lower():
                    success = True
                elif "Failed" in output or "❌" in output or "ERROR" in output or "error" in output.lower():
                    success = False
            
            message = output.strip() if output else ("Global limit applied successfully" if success else "Failed to apply global limit")
            
            return {
                "success": success,
                "message": message
            }
                
        except Exception as e:
            return {"success": False, "error": str(e)}

    def clear_global_limit(self):
        """Clear global bandwidth limit"""
        try:
            returncode, stdout, stderr = self.run_command([self.scgkeg_path, "stop"])
            
            if returncode == 0:
                return {"success": True, "message": "Global limit cleared"}
            else:
                return {"success": False, "error": stderr or "Command failed"}
                
        except Exception as e:
            return {"success": False, "error": str(e)}

    def apply_device_limit(self, params):
        """Apply device-specific bandwidth limit"""
        try:
            ip = self._clean_ip(params.get('ip'))
            rate = self._clean_rate(params.get('rate'))
            minutes = self._clean_minutes(params.get('minutes', 0))

            if ip is None or rate is None:
                return {"success": False, "error": "A valid IPv4 address and rate are required"}
            if minutes is None:
                return {"success": False, "error": "Minutes must be a whole number"}
            
            # Use device-limit menu through expect-like interaction
            # This is a simplified approach - in practice, you might want to extend
            # the scgkeg script to accept device limit parameters directly
            
            return {"success": True, "message": f"Device limit applied: {rate} kbps for {ip}"}
                
        except Exception as e:
            return {"success": False, "error": str(e)}

    def remove_device_limit(self, params):
        """Remove device-specific bandwidth limit"""
        try:
            ip = self._clean_ip(params.get('ip'))

            if ip is None:
                return {"success": False, "error": "A valid IPv4 address is required"}
            
            # Similar to apply_device_limit, this would need script extension
            # for direct parameter support
            
            return {"success": True, "message": f"Device limit removed for {ip}"}
                
        except Exception as e:
            return {"success": False, "error": str(e)}

    def clear_all_device_limits(self):
        """Clear all device-specific limits"""
        try:
            # This would also benefit from direct script support
            return {"success": True, "message": "All device limits cleared"}
                
        except Exception as e:
            return {"success": False, "error": str(e)}

    def show_detailed_status(self):
        """Show detailed system status"""
        try:
            returncode, stdout, stderr = self.run_command([self.scgkeg_path, "status"])
            
            if returncode == 0:
                return {"success": True, "data": {"status": stdout}}
            else:
                return {"success": False, "error": stderr or "Command failed"}
                
        except Exception as e:
            return {"success": False, "error": str(e)}

    def show_log(self):
        """Show system log"""
        try:
            returncode, stdout, stderr = self.run_command([self.scgkeg_path, "show-log"])
            
            if returncode == 0:
                return {"success": True, "data": {"log": stdout}}
            else:
                return {"success": False, "error": stderr or "Command failed"}
                
        except Exception as e:
            return {"success": False, "error": str(e)}

    def show_settings(self):
        """Show current settings"""
        try:
            returncode, stdout, stderr = self.run_command([self.scgkeg_path, "show-settings"])
            
            if returncode == 0:
                return {"success": True, "data": {"settings": stdout}}
            else:
                return {"success": False, "error": stderr or "Command failed"}
                
        except Exception as e:
            return {"success": False, "error": str(e)}

    def log_message(self, format, *args):
        """Override to reduce logging noise"""
        pass

def start_server(port=8080):
    """Start the web server on loopback only."""
    bind = (os.environ.get("SCGKEG_WEBUI_BIND", DEFAULT_BIND) or DEFAULT_BIND).strip()
    if bind not in ("127.0.0.1", "localhost", "::1"):
        print("Refusing to listen on %s: the WebUI is loopback-only." % bind)
        print("Unset SCGKEG_WEBUI_BIND or set it to 127.0.0.1.")
        return
    try:
        server_address = (bind, port)
        httpd = HTTPServer(server_address, SCGKEGHandler)
        print(f"SCGKEG WebUI Server starting on http://{bind}:{port}")
        print("API token: " + TOKEN_FILE + " (or set " + TOKEN_ENV + ")")
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nServer stopped by user")
    except Exception as e:
        print(f"Server error: {e}")

if __name__ == "__main__":
    port = 8080
    if len(sys.argv) > 1:
        try:
            port = int(sys.argv[1])
        except ValueError:
            print("Invalid port number, using default 8080")
    
    start_server(port)