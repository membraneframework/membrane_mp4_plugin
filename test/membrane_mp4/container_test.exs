defmodule Membrane.MP4.ContainerTest do
  use ExUnit.Case, async: true
  alias Membrane.MP4.Container

  @cmaf_fixtures "test/fixtures/cmaf"
  @isom_fixtures "test/fixtures/isom"

  defp test_parse_serialize(fixtures, reference) do
    data = fixtures |> Path.join(reference) |> File.read!()
    assert {boxes, <<>>} = data |> Container.parse!()
    assert boxes |> Container.serialize!() == data
  end

  defp gated_off_moof(sample_count) do
    trun = <<20::32, "trun", 0::8, 0x1::24, sample_count::32, 0::signed-32>>
    traf = <<8 + byte_size(trun)::32, "traf", trun::binary>>
    <<8 + byte_size(traf)::32, "moof", traf::binary>>
  end

  defp sized_list_schema(entry) do
    [
      test: [
        version: 0,
        fields: [count: {:uint32, store: :count}, table: {:list, entry, length: :count}]
      ]
    ]
  end

  defp test_partial(file, boxes_expected) do
    data = @isom_fixtures |> Path.join(file) |> File.read!()
    data_size = byte_size(data) - 1
    <<partial::binary-size(^data_size), _last::binary-size(1)>> = data
    assert {:ok, boxes, <<_rest::binary>>} = Container.parse(partial)
    assert boxes |> Enum.map(&elem(&1, 0)) == boxes_expected
  end

  test "video" do
    test_parse_serialize(@cmaf_fixtures, "ref_video_header.mp4")
    test_parse_serialize(@cmaf_fixtures, "ref_video_segment1.m4s")
    test_parse_serialize(@cmaf_fixtures, "ref_video_segment2.m4s")
    test_parse_serialize(@isom_fixtures, "ref_video.mp4")
  end

  test "audio" do
    test_parse_serialize(@cmaf_fixtures, "ref_audio_header.mp4")
    test_parse_serialize(@cmaf_fixtures, "ref_audio_segment1.m4s")
    test_parse_serialize(@cmaf_fixtures, "ref_audio_segment2.m4s")
    test_parse_serialize(@cmaf_fixtures, "ref_audio_segment3.m4s")
    test_parse_serialize(@isom_fixtures, "ref_aac.mp4")
  end

  test "two tracks" do
    test_parse_serialize(@isom_fixtures, "ref_two_tracks.mp4")
  end

  test "partial data" do
    test_partial("ref_video.mp4", [:ftyp, :mdat])
    test_partial("ref_video_fast_start.mp4", [:ftyp, :moov])
    test_partial("ref_aac.mp4", [:ftyp, :mdat])
    test_partial("ref_aac_fast_start.mp4", [:ftyp, :moov])
  end

  test "skip box" do
    {boxes, <<>>} =
      @cmaf_fixtures |> Path.join("with_skip.m4s") |> File.read!() |> Container.parse!()

    assert Keyword.has_key?(boxes, :skip)
  end

  test "box with unknown name is stored as :unknown and round-trips through serialization" do
    unknown_name = "zz9z"
    unknown_content = <<0, 1, 2, 3>>

    unknown_box =
      <<8 + byte_size(unknown_content)::32, unknown_name::binary, unknown_content::binary>>

    known_data = @cmaf_fixtures |> Path.join("ref_audio_segment1.m4s") |> File.read!()
    data = unknown_box <> known_data

    {boxes, <<>>} = Container.parse!(data)

    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown_name) end
    assert [{:unknown, %{name: ^unknown_name, content: ^unknown_content}} | _rest] = boxes
    assert Container.serialize!(boxes) == data
  end

  test "box defined in a custom schema is parsed as its atom, not :unknown" do
    _ensure_atom_exists = :atom
    assert String.to_existing_atom("atom") == :atom

    box_content = <<0, 1, 2, 3>>
    box_data = <<8 + byte_size(box_content)::32, "atom", box_content::binary>>

    custom_schema = Container.Schema.parse(atom: [black_box?: true])

    assert {:ok, [{:atom, %{content: ^box_content}}], <<>>} =
             Container.parse(box_data, custom_schema)
  end

  test "box name not in schema is stored as :unknown even if its atom already exists in the VM" do
    # :atom is a valid Elixir atom, but "atom" is not a known MP4 box name
    _ensure_atom_exists = :atom
    assert String.to_existing_atom("atom") == :atom

    box_name = "atom"
    box_content = <<0, 1, 2, 3>>

    box_data =
      <<8 + byte_size(box_content)::32, box_name::binary, box_content::binary>>

    {boxes, <<>>} = Container.parse!(box_data)

    assert [{:unknown, %{name: ^box_name, content: ^box_content}}] = boxes
    assert Container.serialize!(boxes) == box_data
  end

  test "fixed-width lists are kept packed and decode on enumeration" do
    {boxes, <<>>} =
      @isom_fixtures |> Path.join("ref_two_tracks.mp4") |> File.read!() |> Container.parse!()

    stsz = Container.get_box(boxes, [:moov, :trak, :mdia, :minf, :stbl, :stsz])

    assert %Container.PackedList{} = stsz.fields.entry_list
    assert Enum.count(stsz.fields.entry_list) == stsz.fields.sample_count
    <<first::32, second::32, _rest::binary>> = stsz.fields.entry_list.data
    assert Enum.take(stsz.fields.entry_list, 2) == [%{entry_size: first}, %{entry_size: second}]
    assert Enum.at(stsz.fields.entry_list, 1) == %{entry_size: second}
    assert Enum.slice(stsz.fields.entry_list, 0..1) == Enum.take(stsz.fields.entry_list, 2)

    assert Enum.slice(stsz.fields.entry_list, 1..-1//2) ==
             stsz.fields.entry_list |> Enum.drop(1) |> Enum.take_every(2)

    assert boxes |> Container.serialize!() |> Container.parse!() == {boxes, <<>>}
  end

  test "parse error" do
    <<0, 0, 0, 24, pre_cut::18-binary, _cut::2-binary, post_cut::binary>> =
      @cmaf_fixtures |> Path.join("ref_video_header.mp4") |> File.read!()

    data = <<0, 0, 0, 22>> <> pre_cut <> post_cut
    assert Container.parse(data) == {:error, box: :ftyp, field: :compatible_brands, data: "mp"}
    assert_raise RuntimeError, ~r/Error parsing MP4/, fn -> Container.parse!(data) end
  end

  test "serialize error" do
    assert {:ok, mp4, <<>>} =
             @cmaf_fixtures
             |> Path.join("ref_video_header.mp4")
             |> File.read!()
             |> Container.parse()

    mp4 = Container.update_box(mp4, :ftyp, [:fields, :major_brand], fn _brand -> 123 end)
    assert Container.serialize(mp4) == {:error, box: :ftyp, field: :major_brand}
    assert_raise RuntimeError, ~r/Error serializing MP4/, fn -> Container.serialize!(mp4) end
  end

  test "trun with no per-sample fields parses to no samples and round-trips" do
    data = gated_off_moof(5)
    {boxes, <<>>} = Container.parse!(data)
    [{:moof, moof}] = boxes
    fields = moof.children[:traf].children[:trun].fields

    assert fields.samples == []
    assert fields.sample_count == 5
    assert Container.serialize!(boxes) == data
  end

  test "an empty fixed-width list is an empty packed list" do
    schema = Container.Schema.parse(test: [fields: [table: {:list, :uint32}]])

    assert {:ok, [test: %{fields: %{table: %Container.PackedList{} = table}}], <<>>} =
             Container.parse(<<8::32, "test">>, schema)

    assert Enum.to_list(table) == []
  end

  test "a list of 0-bit-wide entries is empty and leaves its data as a leftover" do
    schema =
      Container.Schema.parse(
        test: [
          fields: [
            flag: {:uint8, store: :flag},
            table: {:list, [v: {:uint8, when: {:flag, value: 1}}]}
          ]
        ]
      )

    assert {:ok, [test: %{fields: %{table: []}}], <<>>} =
             Container.parse(<<9::32, "test", 0>>, schema)

    assert Container.parse(<<10::32, "test", 0, 7>>, schema) ==
             {:error, box: :test, reason: {:non_empty_leftover, <<7>>}}
  end

  test "a malformed entry in a sized list is an error, not a raise" do
    schema = Container.Schema.parse(sized_list_schema([{:reserved, <<0>>}, v: :uint8]))
    body = <<2::32, 0, 1, 0xFF, 2>>
    data = <<8 + byte_size(body)::32, "test", body::binary>>

    assert Container.parse(data, schema) ==
             {:error, box: :test, field: :table, field: :reserved, expected: <<0>>}
  end

  test "sized list whose entries could differ in width is rejected by the schema" do
    assert_raise RuntimeError, ~r/must not store/, fn ->
      {:uint32, store: :whatever} |> sized_list_schema() |> Container.Schema.parse()
    end

    assert_raise RuntimeError, ~r/is not of a fixed width/, fn ->
      :bin |> sized_list_schema() |> Container.Schema.parse()
    end
  end

  describe "QuickTime" do
    test "movie parses and serializes to a movie with the same boxes" do
      for file <- ["quicktime_h264.mov", "quicktime_hevc.mov"] do
        {boxes, <<>>} = @isom_fixtures |> Path.join(file) |> File.read!() |> Container.parse!()
        {reparsed, <<>>} = boxes |> Container.serialize!() |> Container.parse!()

        assert drop_sizes(reparsed) == drop_sizes(boxes)
      end
    end

    test "a known box in an unexpected parent is stored as :unknown and round-trips" do
      hdlr = <<12::32, "hdlr", 1, 2, 3, 4>>
      minf = <<8 + byte_size(hdlr)::32, "minf", hdlr::binary>>
      mdia = <<8 + byte_size(minf)::32, "mdia", minf::binary>>
      trak = <<8 + byte_size(mdia)::32, "trak", mdia::binary>>
      data = <<8 + byte_size(trak)::32, "moov", trak::binary>>

      assert {boxes, <<>>} = Container.parse!(data)

      assert [unknown: %{name: "hdlr", content: <<1, 2, 3, 4>>}] =
               Container.get_box(boxes, [:moov, :trak, :mdia, :minf]).children

      assert Container.serialize!(boxes) == data
    end

    test "an ignored field accepts any value and is serialized as its default" do
      schema = Container.Schema.parse(test: [fields: [ignored: <<0::16>>, v: :uint8]])

      assert {:ok, boxes, <<>>} = Container.parse(<<11::32, "test", 1, 2, 3>>, schema)
      assert [test: %{fields: %{v: 3}}] = boxes
      assert Container.serialize!(boxes, schema) == <<11::32, "test", 0, 0, 3>>

      assert Container.parse(<<9::32, "test", 1>>, schema) ==
               {:error, box: :test, field: :ignored, data: <<1>>}
    end

    test "only a 32-bit zero may follow the last child box" do
      schema = Container.Schema.parse(test: [fields: [v: :uint8]])

      assert {:ok, [test: %{fields: %{v: 1}}], <<>>} =
               Container.parse(<<13::32, "test", 1, 0::32>>, schema)

      assert {:error, box: :test, reason: {:non_empty_leftover, <<1::32>>}} =
               Container.parse(<<13::32, "test", 1, 1::32>>, schema)
    end

    defp drop_sizes(boxes) do
      Enum.map(boxes, fn {name, box} ->
        box = Map.drop(box, [:size, :header_size])
        {name, if(box[:children], do: Map.update!(box, :children, &drop_sizes/1), else: box)}
      end)
    end
  end
end
