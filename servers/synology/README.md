# Synology

← [Back to project](https://github.com/magnum/emcp)

EmCP integration for a Synology NAS through the DSM Web API. One instance is one NAS. EmCP signs in with `SYNO.API.Auth`, keeps the session, and calls File Station, Download Station, system, user, and any other `SYNO.*` API the account can reach.

The shape of the login and the service calls follows [mcp-server-synology](https://github.com/atom2ueki/mcp-server-synology). EmCP already owns the MCP session, so this integration does not proxy a second MCP server.

## MCP endpoint

```text
${EMCP_PUBLIC_URL}/servers/synology/<id>/mcp
```

Operator UI: `/servers/<id>/auth`

## Credentials

| Variable | Purpose |
| --- | --- |
| `SYNOLOGY_URL` | NAS origin. HTTPS is usually `https://host:5001`. HTTP is `http://host:5000`. A bare `host:5000` is treated as HTTP. Anything else without a scheme is HTTPS. |
| `SYNOLOGY_USERNAME` | DSM account. Tool permissions are this account's permissions. |
| `SYNOLOGY_PASSWORD` | DSM password. Sent in the login form body, not the query string. |
| `SYNOLOGY_OTP_CODE` | Optional one-time authenticator code. Used only for the first login when no device token is stored. |
| `SYNOLOGY_DEVICE_ID` | Trusted-device token (`did`). Stored automatically after that first 2FA login. Later logins, including a session that DSM expired, send it and skip the code. |
| `SYNOLOGY_VERIFY_SSL` | `false` by default. The NAS certificate is usually self-signed. Set `true` when the certificate is one this host trusts. |
| `SYNOLOGY_ALLOW_WRITE` | Type default is `false`. The instance checkbox `allow_write` gates mutating tools. |
| `SYNOLOGY_TIMEOUT` | Per-request timeout in seconds (default `30`). |

Login uses `session=webui` and `enable_syno_token=yes`. DSM 7.3 and later expect the returned token as `X-SYNO-TOKEN` on later calls. EmCP tries auth versions 7, 6, 3, then 2. The first 2FA login tries version 6 first, because that is the version that returns a device token. A redirect is refused. Put the final URL in `SYNOLOGY_URL`.

DSM error 106, 107, or 119 means the session is gone. EmCP logs in again and retries the call once.

## Read tools

| Tool | DSM API |
| --- | --- |
| `synology_system_info` | `SYNO.Core.System` `info`, or `SYNO.DSM.Info` `getinfo` |
| `synology_utilization` | `SYNO.Core.System.Utilization` `get` |
| `synology_disks` | `SYNO.Core.Storage.Disk` `list` |
| `synology_disk_smart` | `SYNO.Storage.CGI.Smart` `get_smart_info` |
| `synology_volumes` | `SYNO.Core.Storage.Volume` `list` |
| `synology_storage_pools` | `SYNO.Core.Storage.Pool` `list` |
| `synology_network` | `SYNO.Core.Network` `get` |
| `synology_packages` | `SYNO.Core.Package` `list` |
| `synology_ups` | `SYNO.Core.ExternalDevice.UPS` `get` |
| `synology_system_log` | `SYNO.Core.SyslogClient.Log` `list` |
| `synology_health_summary` | The system, utilization, disk, volume, pool, and network calls above |
| `synology_containers` | `SYNO.Docker.Container` `list` |
| `synology_luns` | `SYNO.Core.ISCSI.LUN` `list` |
| `synology_list_shares` | `SYNO.FileStation.List` `list_share` |
| `synology_list_directory` | `SYNO.FileStation.List` `list` |
| `synology_file_info` | `SYNO.FileStation.List` `getinfo` |
| `synology_search_files` | `SYNO.FileStation.Search` |
| `synology_read_file` | `SYNO.FileStation.Download` `download` |
| `synology_download_info` | `SYNO.DownloadStation.Info` `getinfo` |
| `synology_download_tasks` | `SYNO.DownloadStation2.Task` `list` |
| `synology_download_statistics` | `SYNO.DownloadStation.Statistic` `getinfo` |
| `synology_list_users` | `SYNO.Core.User` `list` |
| `synology_get_user` | `SYNO.Core.User` `get` |
| `synology_list_groups` | `SYNO.Core.Group` `list` |
| `synology_list_group_members` | `SYNO.Core.Group.Member` `list` |
| `synology_user_permissions` | `SYNO.Core.Share.Permission` `list_by_user` |
| `synology_describe_api` | `SYNO.API.Info` `query` |

File Station paths start with `/`. `additional` fields are sent as a JSON array. DSM 7.3 ignores the older comma-separated form. Search matches a case-insensitive substring. DSM sometimes drops a search task immediately after `start`. The tool retries.

`synology_read_file` defaults to 256 KiB and refuses more than 1 MiB, so the reply stays inside the tool response limit. `encoding` is `text` or `base64`.

## Write tools

These stay disabled until `allow_write` is on.

| Tool | DSM API |
| --- | --- |
| `synology_create_folder` | `SYNO.FileStation.CreateFolder` `create` |
| `synology_write_file` | `SYNO.FileStation.Upload` `upload` |
| `synology_rename` | `SYNO.FileStation.Rename` `rename` |
| `synology_copy` | `SYNO.FileStation.CopyMove` `start` |
| `synology_move` | `SYNO.FileStation.CopyMove` `start`, or rename inside the same folder |
| `synology_delete` | `SYNO.FileStation.Delete` `start` |
| `synology_download_create` | `SYNO.DownloadStation2.Task` `create` |
| `synology_download_pause` | `SYNO.DownloadStation2.Task` `pause` |
| `synology_download_resume` | `SYNO.DownloadStation2.Task` `resume` |
| `synology_download_delete` | `SYNO.DownloadStation2.Task` `delete` |
| `synology_create_user` | `SYNO.Core.User` `create` |
| `synology_set_user` | `SYNO.Core.User` `set` |
| `synology_delete_user` | `SYNO.Core.User` `delete` |
| `synology_set_user_groups` | `SYNO.Core.User.Group` `join` |
| `synology_set_user_permissions` | `SYNO.Core.Share.Permission` `set_by_user_group` |

`synology_delete` refuses `/`, a share root such as `/documents`, and system paths such as `/volume1` and `/homes`. Delete a file inside the share instead.

`synology_download_create` accepts `http`, `https`, `ftp`, and `magnet` URIs. The NAS downloads them. The destination folder has to exist.

Group changes are asynchronous on DSM. `synology_set_user_groups` sends `join_group` and `leave_group`. Check the result with `synology_list_group_members`.

## Other DSM services

`synology_call` posts or gets any `SYNO.*` method. `synology_describe_api` shows the cgi path and the versions the NAS implements. Container Manager, reverse proxy, NFS, package updates, and the rest of SAN Manager are reached this way.

```text
synology_call api=SYNO.Docker.Container method=list post=true params={"limit":-1,"type":"all"}
synology_call api=SYNO.Core.ISCSI.Target method=list
```

A method whose name creates, deletes, starts, stops, or otherwise mutates is refused until allow write is on. `post=true` is treated as a write even when the method name looks like a read. A `_sid` parameter is ignored. A password parameter is forwarded only when the DSM method needs one, and the activity log redacts it.
