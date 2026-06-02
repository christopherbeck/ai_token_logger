
create or replace
package body ai_token_usage_api as

  -- Constants
  RAW_DATA     constant varchar2(100) := '$.raw';
  SESSION_ID   constant varchar2(100) := RAW_DATA || '.session_id';
  EVENT_ID     constant varchar2(100) := RAW_DATA || '.event_id';
  ENDED_AT     constant varchar2(100) := RAW_DATA || '.ended_at';
  DURATION_MS  constant varchar2(100) := RAW_DATA || '.duration_ms';
  STATUS       constant varchar2(100) := RAW_DATA || '.status';
  PROJECT_NAME constant varchar2(100) := RAW_DATA || '.project_name';
  GIT_BRANCH   constant varchar2(100) := RAW_DATA || '.get_branch';
  USAGE        constant varchar2(100) := RAW_DATA || '.usage';
  TOTAL_TOKENS constant varchar2(100) := RAW_DATA || USAGE || '.total_tokens';

  procedure process_codex_log( p_json_body clob ) is
  begin

    insert into ai_token_usage_log(
      session_id,
      event_id,
      event_ts,
      duration_ms,
      --
      status,
      error,
      --
      user_id,
      display_name,
      email,
      --
      project_name,
      project_path,
      git_local_repo_name,
      git_remote_repo_name,
      git_branch,
      --
      ai_provider,
      ai_model,
      ai_model_version,
      --
      total_tokens,
      input_tokens,
      output_tokens,
      cached_input_tokens,
      reasoning_tokens,
      --
      client_host,
      client_os,
      client_os_version,
      client_shell,
      client_user )
    values(
      json_value( p_json_body, '$.raw.session_id' ),
      json_value( p_json_body, '$.raw.event_id' ),
      to_timestamp_tz( json_value( p_json_body, '$.raw.ended_at' ), 'yyyy-mm-dd"T"hh24:mi:sstzh:tzm' ),
      json_value( p_json_body, '$.raw.duration_ms' ),
      json_value( p_json_body, '$.raw.status' ),
      json_value( p_json_body, '$.interaction.error' ),
      --
      json_value( p_json_body, '$.actor.user_id' ),
      json_value( p_json_body, '$.actor.display_name' ),
      json_value( p_json_body, '$.actor.email' ),
      --
      json_value( p_json_body, '$.project.name' ),
      json_value( p_json_body, '$.project.path' ),
      json_value( p_json_body, '$.project.git_local_repo_name' ),
      json_value( p_json_body, '$.project.git_remote_repo_name' ),
      json_value( p_json_body, '$.project.git_branch' ),
      --
      json_value( p_json_body, '$.ai.provider' ),
      json_value( p_json_body, '$.ai.model' ),
      json_value( p_json_body, '$.ai.model_version' ),
      --
      json_value( p_json_body, '$.usage.total_tokens' ),
      json_value( p_json_body, '$.usage.input_tokens' ),
      json_value( p_json_body, '$.usage.output_tokens' ),
      json_value( p_json_body, '$.usage.cached_input_tokens' ),
      json_value( p_json_body, '$.usage.reasoning_tokens' ),
      --
      --
      --
      json_value( p_json_body, '$.client.hostname' ),
      json_value( p_json_body, '$.client.os' ),
      json_value( p_json_body, '$.client.os_version' ),
      json_value( p_json_body, '$.client.shell' ),
      json_value( p_json_body, '$.client.user' )
    );


  end process_codex_log;

end ai_token_usage_api;
/
