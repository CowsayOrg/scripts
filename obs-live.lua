-- OBS script: Start Streaming runs live-now.sh, which tells Discord once YouTube is live.
-- Add it once in OBS: Tools > Scripts > +

obs = obslua

function script_description()
    return "On Start Streaming, runs live-now.sh: it waits for YouTube to go live, then posts on Discord."
end

local function on_event(event)
    if event == obs.OBS_FRONTEND_EVENT_STREAMING_STARTED then
        -- in the background (&), or OBS would freeze until it ends
        os.execute('"' .. script_path() .. 'live-now.sh" > /dev/null 2>&1 &')
    end
end

function script_load(settings)
    obs.obs_frontend_add_event_callback(on_event)
end
