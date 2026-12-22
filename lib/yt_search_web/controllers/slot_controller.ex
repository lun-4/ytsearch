defmodule YtSearchWeb.SlotController do
  use YtSearchWeb, :controller
  require Logger
  alias YtSearch.AudioConfig
  alias YtSearch.Slot
  alias YtSearch.Mp4Link
  alias YtSearch.Subtitle
  alias YtSearch.Chapters
  alias YtSearchWeb.UserAgent

  def fetch_video(conn, %{"slot_id" => slot_id_query}) do
    {slot_id, _} = slot_id_query |> Integer.parse()

    case Slot.fetch_by_id(slot_id) do
      nil ->
        Logger.warning("unavailable (slot not found)")

        conn
        |> put_status(404)
        |> assign(:slot, nil)
        |> render("slot.json")

      slot ->
        conn
        |> redirect(external: slot |> Slot.youtube_url())
    end
  end

  def parse_slot_id(slot_id) do
    case slot_id |> Integer.parse() do
      {slot_id_int, ""} -> {:ok, slot_id_int}
      _ -> {:error, :invalid_slot_id}
    end
  end

  defp conn_has_invalid_slot(conn) do
    conn
    |> put_status(404)
    |> assign(:slot, nil)
    |> render("slot.json")
  end

  defp fetch_slot(slot_id) do
    case Slot.fetch_by_id(slot_id) do
      nil ->
        Logger.warning("unavailable to refresh (slot not found)")
        {:error, :slot_not_found}

      slot ->
        {:ok, slot}
    end
  end

  defp refresh_slot(slot) do
    # Slot.refresh is internally gated on min_time_between_refreshes
    slot |> Slot.refresh()

    :ok
  end

  def refresh(conn, %{"slot_id" => slot_id_query}) do
    with {:ok, slot_id} <- parse_slot_id(slot_id_query),
         {:ok, slot} <- fetch_slot(slot_id),
         :ok <- refresh_slot(slot) do
      conn
      |> put_status(200)
      |> json(%{})
    else
      {:error, :invalid_slot_id} ->
        conn_has_invalid_slot(conn)

      {:error, :slot_not_found} ->
        conn_has_invalid_slot(conn)
    end
  end

  # same as angel of death's reply
  @image_reply Path.join(:code.priv_dir(:yt_search), "static/retry.png")

  def refresh_with_image_reply(conn, %{"slot_id" => slot_id_query}) do
    case UserAgent.on(conn) do
      :unity ->
        with {:ok, slot_id} <- parse_slot_id(slot_id_query),
             {:ok, slot} <- fetch_slot(slot_id),
             :ok <- refresh_slot(slot) do
          conn
          |> put_resp_header("content-type", "image/png")
          |> resp(200, File.read!(@image_reply))
        else
          {:error, :invalid_slot_id} ->
            conn_has_invalid_slot(conn)

          {:error, :slot_not_found} ->
            conn_has_invalid_slot(conn)
        end

      # video players can use /qr/ to redirect to youtube, bypassing server-side resolving
      # this is same as /yt/ but using UA for overloading the url
      _ ->
        with {:ok, slot_id} <- parse_slot_id(slot_id_query),
             {:ok, slot} <- fetch_slot(slot_id) do
          conn
          |> redirect(external: slot |> Slot.youtube_url())
        else
          {:error, :invalid_slot_id} ->
            Logger.warning("unavailable (invalid parse)")
            redirect_to(conn, nil)

          {:error, :slot_not_found} ->
            Logger.warning("unavailable (not found)")
            redirect_to(conn, nil)
        end
    end
  end

  @error_video_directory Path.join(:code.priv_dir(:yt_search), "static/redirect_errors")

  defp show_error_video(conn, error_code) do
    conn =
      conn
      |> put_resp_header("yts-failure-code", error_code)

    YtSearch.Youtube.ErrorVideoCounter.inc(error_code)

    # let ops override error videos so actual file sending is offloaded
    external_url =
      case System.fetch_env("YTS_ERROR_VIDEO_URL_#{error_code}") do
        :error -> nil
        {:ok, ""} -> nil
        {:ok, url} -> url
      end

    if conn.assigns[:want_stream] do
      # we can't redirect to a video when the quest player is in stream mode
      # so... 404 it
      conn
      |> put_status(404)
      |> text("error happened: #{error_code}")
    else
      if external_url == nil do
        conn
        |> put_resp_content_type("video/mp4", nil)
        |> send_file(
          200,
          Path.join(
            @error_video_directory,
            "yts_error_message_#{error_code |> String.downcase()}.mp4"
          )
        )
      else
        conn
        |> redirect(external: external_url)
      end
    end
  end

  defp redirect_to(conn, link) do
    cond do
      link == nil ->
        # redirect to E00
        show_error_video(conn, "E00")

      link.mp4_link == nil ->
        show_error_video(conn, link.error_reason)

      true ->
        conn
        |> redirect(external: link.mp4_link)
    end
  end

  defp handle_quest_video(conn, slot) do
    constants = Application.get_env(:yt_search, YtSearch.Constants)

    # let the client's yt-dlp resolve topic uploads on its own
    googlevideo? =
      constants[:redirect_to_googlevideo?] and
        not (constants[:topic_upload_to_yt?] == true and slot.topic)

    if googlevideo? do
      case Mp4Link.maybe_fetch_upstream(slot) do
        {:ok, link} ->
          redirect_to(conn, link)

        {:error, %Mp4Link{} = link} ->
          redirect_to(conn, link)

        {:error, _} = error ->
          Logger.error("failed to fetch upstream: #{inspect(error)}")
          redirect_to(conn, nil)
      end
    else
      conn
      |> redirect(external: slot |> Slot.youtube_url())
    end
  end

  def fetch_redirect(conn, %{"slot_id" => slot_id_query}) do
    {slot_id, _} = slot_id_query |> Integer.parse()

    case Slot.fetch_by_id(slot_id) do
      nil ->
        Logger.warning("unavailable (not found)")
        redirect_to(conn, nil)

      slot ->
        accept_header =
          case Plug.Conn.get_req_header(conn, "accept") do
            [] -> nil
            [value | _] -> value
          end

        # If Accept header is exactly "image/*", return raw thumbnail
        if accept_header == "image/*" do
          alias YtSearch.Thumbnail

          case Thumbnail.fetch(slot.youtube_id) do
            nil ->
              conn
              |> put_status(404)
              |> text("thumbnail not found")

            thumb ->
              case Thumbnail.blob(thumb.id) do
                nil ->
                  conn
                  |> put_status(404)
                  |> text("thumbnail file not found")

                binary_data ->
                  conn
                  |> put_resp_content_type(thumb.mime_type, nil)
                  |> resp(200, binary_data)
              end
          end
        else
          # Retain current behavior for Accept: "*/*" or missing/empty header
          case UserAgent.on(conn) do
            :unity ->
              # Submit view to trending node (fire-and-forget)
              YtSearch.TrendingClient.submit_view(slot)
              do_slot_metadata(conn, slot)

            _ ->
              case YtSearch.Slot.type(slot) do
                :video ->
                  handle_quest_video(conn, slot)

                :livestream ->
                  conn
                  |> redirect(external: slot |> Slot.youtube_url())
              end
          end
        end
    end
  end

  def fetch_redirect_yt(conn, %{"slot_id" => slot_id_query}) do
    {slot_id, _} = slot_id_query |> Integer.parse()

    case Slot.fetch_by_id(slot_id) do
      nil ->
        Logger.warning("unavailable (not found)")
        redirect_to(conn, nil)

      slot ->
        # always redirect
        conn
        |> redirect(external: slot |> Slot.youtube_url())
    end
  end

  def fetch_stream_redirect(conn, args) do
    conn
    |> assign(:want_stream, true)
    |> fetch_redirect(args)
  end

  defp do_slot_metadata(conn, slot) do
    # Slot.refresh is internally gated on min_time_between_refreshes
    slot |> Slot.refresh()

    subtitle_task =
      Task.Supervisor.async_nolink(YtSearch.SlotMetadataSupervisor, fn ->
        do_subtitles(slot)
      end)

    sponsorblock_task =
      Task.Supervisor.async_nolink(YtSearch.SlotMetadataSupervisor, fn ->
        do_sponsorblock(slot) |> json_fragment()
      end)

    chapters_task =
      Task.Supervisor.async_nolink(YtSearch.SlotMetadataSupervisor, fn ->
        do_chapters(slot) |> json_fragment()
      end)

    audio_config_task =
      Task.Supervisor.async_nolink(YtSearch.SlotMetadataSupervisor, fn ->
        do_audio_config(slot) |> json_fragment()
      end)

    subtitle = YtSearch.Youtube.Util.maybe_await(subtitle_task)
    sponsorblock_data = YtSearch.Youtube.Util.maybe_await(sponsorblock_task)
    chapters_data = YtSearch.Youtube.Util.maybe_await(chapters_task)
    audio_config = YtSearch.Youtube.Util.maybe_await(audio_config_task)

    Logger.debug("got sub: #{inspect(subtitle)}")

    conn
    |> json(%{
      duration: slot.video_duration,
      subtitle_data:
        if subtitle != nil do
          YtSearch.Subtitle.blob(subtitle)
        else
          nil
        end,
      sponsorblock_segments: sponsorblock_data,
      chapters: chapters_data,
      audio_config: audio_config,
      ctas:
        if subtitle != nil do
          subtitle.cta["ctas"]
        else
          nil
        end
    })
  end

  defp valid_subtitle_from_list(subtitles) do
    real_subtitles =
      subtitles
      |> Enum.filter(fn sub ->
        sub.language != "notfound"
      end)

    original? =
      real_subtitles
      |> Enum.find(fn subtitle ->
        String.ends_with?(subtitle.language, "-orig")
      end)

    if original? != nil do
      original?
    else
      real_subtitles |> Enum.at(0)
    end
  end

  defp subtitles_for(slot) do
    subtitles = Subtitle.fetch(slot.youtube_id)

    if Enum.empty?(subtitles) do
      :no_requested_subtitles
    else
      case valid_subtitle_from_list(subtitles) do
        nil -> :no_subtitles_found
        subtitle -> subtitle
      end
    end
  end

  defp do_subtitles(slot, recursing \\ false) do
    # 1. fetch once, to see if we dont need to acquire the mutex
    # 2. fetch again inside the mutex, in the case another process was
    # already fetching the subtitles
    # 3. fetch after requesting a fetch, for the process that did the
    # hard job of calling youtube

    case subtitles_for(slot) do
      :no_requested_subtitles ->
        case YtSearch.MetadataExtractor.Worker.subtitles(slot.youtube_id) do
          {:ok, subtitles} ->
            subtitles
            |> valid_subtitle_from_list()
            |> then(fn maybe_subtitle ->
              if maybe_subtitle == nil do
                nil
              else
                maybe_subtitle
              end
            end)

          value ->
            Logger.warning("expected subtitles, got #{inspect(value)}, retrying...")

            if recursing do
              Logger.warning("already retried once, fast-failing!")
              nil
            else
              do_subtitles(slot, true)
            end
        end

      :no_subtitles_found ->
        nil

      data ->
        data
    end
  end

  alias YtSearch.Sponsorblock.Segments

  # the metadata helpers return strings that were Jason.encode!-ed at
  # ingestion time: embed them raw instead of decode!/re-encode round-trips.
  # non-binary values are error tuples from the with fallthroughs, which
  # previously crashed the task inside Jason.decode! and surfaced as nil
  # through maybe_await, so mapping them to nil directly is equivalent
  defp json_fragment(data) when is_binary(data), do: Jason.Fragment.new(data)
  defp json_fragment(_), do: nil

  defp do_sponsorblock(slot) do
    case Segments.fetch(slot.youtube_id) do
      nil ->
        with {:ok, segments_data} <-
               YtSearch.MetadataExtractor.Worker.sponsorblock_segments(slot.youtube_id) do
          segments_data.segments_json
        end

      %Segments{} = segments ->
        segments.segments_json
    end
  end

  defp do_chapters(slot) do
    case Chapters.fetch(slot.youtube_id) do
      nil ->
        with {:ok, chapters} <-
               YtSearch.MetadataExtractor.Worker.chapters(slot.youtube_id) do
          chapters.chapter_data
        end

      %Chapters{} = chapters ->
        chapters.chapter_data
    end
  end

  @spec do_audio_config(Slot.t()) :: String.t()
  defp do_audio_config(%{youtube_id: youtube_id}) do
    case AudioConfig.fetch(youtube_id) do
      nil ->
        with {:ok, metadata} <-
               YtSearch.Metadata.Worker.fetch_for(youtube_id) do
          maybe_config =
            metadata |> Map.get("audioConfig") |> Jason.encode!()

          config = AudioConfig.insert(youtube_id, maybe_config)
          config.audio_config_data
        else
          value ->
            Logger.warning("failed to get audioConfig: #{inspect(value)}")
            "null"
        end

      %AudioConfig{} = audio_config ->
        audio_config.audio_config_data

      v ->
        raise "invalid audioconfig return #{inspect(v)}"
    end
  end
end
