# Jethr

Official [Jet HR public API](https://api-doc.jethr.com/reference/), authenticated with the bearer token from the emcp application.

## MCP endpoint

```text
${EMCP_PUBLIC_URL}/servers/jethr/<id>/mcp
```

Operator UI: `/servers/<id>/auth`

## Credentials

Paste the token created in Jet HR under Impostazioni azienda → API. It is stored as `JETHR_API_TOKEN` and sent as `Authorization: Bearer`.

Production base URL is `https://backend.jethr.com`. For a demo token set `JETHR_API_BASE_URL` to `https://api.demo.jethr.com/backend`.

Read tools are available as soon as the token is saved. Create, update, and delete tools stay off until write methods are enabled for the instance.

## Tools

One tool per published operation, named `jethr_<operationId>`. Examples:

- `jethr_employees_list`, `jethr_employees_retrieve`, `jethr_employee_overviews_list`
- `jethr_payrolls_list`, `jethr_payslips_list`, `jethr_bonuses_list`, `jethr_payslip_extra_availabilities_list`
- `jethr_expenses_list`, `jethr_presence_absence_requests_list`, `jethr_clockings_list`
- `jethr_hirings_list`, `jethr_devices_list`, `jethr_documents_list`, `jethr_shifts_list`

`jethr_uploaded_files_create` sends `filename` and `content_base64` as multipart. The returned UUID is what expense and absence tools expect in their file fields.
