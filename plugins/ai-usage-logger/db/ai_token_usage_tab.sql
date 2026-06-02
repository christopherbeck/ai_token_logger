
create table ai_token_usage_log(
  id number default on null to_number(sys_guid(),'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx')
    constraint ai_token_log__id_nn not null
    constraint ai_token_log__id_pk primary key,
  --
  session_id varchar2(100 char),
  event_id varchar2(255 char),
  event_ts timestamp with local time zone,
  duration_ms number,
  status varchar2(100 char),
  error varchar2(100 char),
  --
  user_id varchar2(100 char),
  display_name varchar2(100 char),
  email varchar2(100 char),
  --
  project_name varchar2(255 char),
  project_path varchar2(255 char),
  git_local_repo_name varchar2(255 char),
  git_remote_repo_name varchar2(255 char),
  git_branch varchar2(100 char),
  --
  ai_provider varchar2(100 char),
  ai_model varchar2(100 char),
  ai_model_version varchar2(100 char),
  --
  total_tokens number,
  input_tokens number,
  output_tokens number,
  cached_input_tokens number,
  reasoning_tokens number,
  --
  client_host varchar2(100 char),
  client_os varchar2(100 char),
  client_os_version varchar2(100 char),
  client_shell varchar2(100 char),
  client_user varchar2(100 char)
)
/
