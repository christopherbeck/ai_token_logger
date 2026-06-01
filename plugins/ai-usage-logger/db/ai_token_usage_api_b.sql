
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
      status,
      project_name,
      git_branch,
      total_tokens )
    values(
      json_value( p_json_body, '$.raw.session_id' ),
      json_value( p_json_body, '$.raw.event_id' ),
      to_timestamp_tz( json_value( p_json_body, '$.raw.ended_at' ), 'yyyy-mm-dd"T"hh24:mi:sstzh:tzm' ),
      json_value( p_json_body, '$.raw.duration_ms' ),
      json_value( p_json_body, '$.raw.status' ),
      json_value( p_json_body, '$.raw.project_name' ),
      json_value( p_json_body, '$.raw.git_branch' ),
      json_value( p_json_body, '$.raw.usage.total_tokens' )
    );


  end process_codex_log;

end ai_token_usage_api;
/
