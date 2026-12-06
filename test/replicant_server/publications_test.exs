defmodule ReplicantServer.PublicationsTest do
  use ReplicantServer.DataCase

  alias ReplicantServer.{Accounts, Collections, Documents, Feed, Publications}
  alias ReplicantServer.Collections.CollectionMember
  alias ReplicantServer.Documents.Document
  alias ReplicantServer.Feed.ChangeEvent

  setup do
    {:ok, user} = Accounts.get_or_create_user("author@example.com")
    {:ok, other} = Accounts.get_or_create_user("reader@example.com")

    {:ok, source} =
      Documents.create_document(user.id, %{
        id: Ecto.UUID.generate(),
        content: %{"title" => "Draft"}
      })

    %{user: user, other: other, source: source}
  end

  defp events_for(doc_id),
    do: Repo.all(from e in ChangeEvent, where: e.doc_id == ^doc_id, order_by: e.seq)

  test "publish copies the source into a read-only publication outside every scope", %{
    user: user,
    source: source
  } do
    assert {:ok, pub} = Publications.publish(user.id, source.id)
    assert pub.id != source.id
    assert pub.read_only
    assert is_nil(pub.user_id)

    assert {pub.author_id, pub.source_doc_id, pub.source_revision} ==
             {user.id, source.id, source.seq}

    assert pub.content == source.content
    assert pub.seq > source.seq
    assert events_for(pub.id) == []
  end

  test "publish refuses other users' documents, publications and deleted sources", %{
    user: user,
    other: other,
    source: source
  } do
    assert {:error, :not_found} = Publications.publish(other.id, source.id)
    {:ok, pub} = Publications.publish(user.id, source.id)
    assert {:error, :not_found} = Publications.publish(user.id, pub.id)
    {:ok, _} = Documents.delete_document(user.id, source.id)
    assert {:error, :not_found} = Publications.publish(user.id, source.id)
  end

  test "publish_update copies the current source and reaches the publication's collections", %{
    user: user,
    source: source
  } do
    {:ok, pub} = Publications.publish(user.id, source.id)
    {:ok, _} = Collections.add("curated", pub.id)
    {:ok, edited} = Documents.replace_content(source, %{"title" => "Final"})

    assert {:ok, updated} = Publications.publish_update(user.id, pub.id)
    assert updated.content == %{"title" => "Final"}
    assert updated.source_revision == edited.seq

    assert %{scope: "collection:curated", kind: "upsert", seq: seq} =
             List.last(events_for(pub.id))

    assert seq == updated.seq
  end

  test "publish_update by a non-author is forbidden; after the source is deleted it is not_found",
       %{user: user, other: other, source: source} do
    {:ok, pub} = Publications.publish(user.id, source.id)
    assert {:error, :forbidden} = Publications.publish_update(other.id, pub.id)
    {:ok, _} = Documents.delete_document(user.id, source.id)
    assert {:error, :not_found} = Publications.publish_update(user.id, pub.id)
  end

  test "unpublish deletes the publication everywhere", %{user: user, other: other, source: source} do
    {:ok, pub} = Publications.publish(user.id, source.id)
    {:ok, _} = Collections.add("curated", pub.id)
    assert {:error, :forbidden} = Publications.unpublish(other.id, pub.id)

    assert {:ok, gone} = Publications.unpublish(user.id, pub.id)
    assert gone.deleted_at

    assert %{kind: "delete", scope: "collection:curated", seq: seq} =
             List.last(events_for(pub.id))

    assert seq == gone.seq
    refute Repo.get_by(CollectionMember, document_id: pub.id)
    assert {:error, :not_found} = Publications.unpublish(user.id, pub.id)
  end

  test "follow creates one following publication and reuses it", %{user: user, source: source} do
    assert {:ok, pub} = Publications.follow(user.id, source.id)
    assert pub.follows_source and pub.read_only and is_nil(pub.frozen_at)
    assert pub.visibility == "private"
    assert {:ok, again} = Publications.follow(user.id, source.id)
    assert again.id == pub.id
    assert events_for(pub.id) == []
  end

  test "follow refuses a source the caller does not own", %{other: other, source: source} do
    assert Publications.follow(other.id, source.id) == {:error, :not_found}
  end

  test "freeze marks the publication and tells its collections", %{
    user: user,
    other: other,
    source: source
  } do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, _} = Collections.ensure_private("added:" <> other.id, other.id)
    {:ok, _} = Collections.add("added:" <> other.id, pub.id)
    assert {:ok, frozen} = Publications.freeze(user.id, pub.id)
    assert frozen.frozen_at
    assert frozen.content == pub.content
    assert [%{kind: "upsert"}, %{kind: "upsert"}] = events_for(pub.id)
    assert {:ok, _} = Publications.freeze(user.id, pub.id)
    assert length(events_for(pub.id)) == 2
  end

  test "follow after freeze unfreezes with the source's current content", %{
    user: user,
    source: source
  } do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, _} = Publications.freeze(user.id, pub.id)

    {:ok, _} =
      Documents.update_document(
        user.id,
        source.id,
        [%{"op" => "replace", "path" => "/title", "value" => "New"}],
        source.content_hash
      )

    assert {:ok, live} = Publications.follow(user.id, source.id)
    assert live.id == pub.id
    assert is_nil(live.frozen_at)
    assert live.content["title"] == "New"
  end

  test "publish_update refuses a frozen follower and leaves its content", %{
    user: user,
    source: source
  } do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, frozen} = Publications.freeze(user.id, pub.id)
    {:ok, _} = Documents.replace_content(source, %{"title" => "Final"})

    assert Publications.publish_update(user.id, pub.id) == {:error, :not_found}
    assert Repo.get(Document, pub.id).content == frozen.content
  end

  test "publish_update refuses a live follower", %{user: user, source: source} do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, _} = Documents.replace_content(source, %{"title" => "Final"})

    assert Publications.publish_update(user.id, pub.id) == {:error, :not_found}
    assert Repo.get(Document, pub.id).content == %{"title" => "Final"}
  end

  test "replace_content on a source reaches its following publication", %{
    user: user,
    other: other,
    source: source
  } do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, _} = Collections.ensure_private("added:" <> other.id, other.id)
    {:ok, _} = Collections.add("added:" <> other.id, pub.id)
    Phoenix.PubSub.subscribe(ReplicantServer.PubSub, Feed.topic("collection:added:" <> other.id))

    {:ok, edited} = Documents.replace_content(source, %{"title" => "Saved"})

    pub_id = pub.id

    assert_receive {:feed_change, %{doc_id: ^pub_id, kind: "upsert"},
                    %Document{id: ^pub_id, content: %{"title" => "Saved"}}}

    assert Documents.get_document(pub.id).source_revision == edited.seq
  end

  test "replace_content refuses a following publication and writes nothing", %{
    user: user,
    source: source
  } do
    {:ok, pub} = Publications.follow(user.id, source.id)

    assert Documents.replace_content(pub, %{"title" => "Edited"}) == {:error, :not_found}

    after_refusal = Documents.get_document(pub.id)
    assert {after_refusal.content, after_refusal.seq} == {pub.content, pub.seq}
  end

  test "freeze by someone else is forbidden", %{user: user, other: other, source: source} do
    {:ok, pub} = Publications.follow(user.id, source.id)
    assert Publications.freeze(other.id, pub.id) == {:error, :forbidden}
  end

  test "a source update reaches its following publication in the same transaction", %{
    user: user,
    other: other,
    source: source
  } do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, _} = Collections.ensure_private("added:" <> other.id, other.id)
    {:ok, _} = Collections.add("added:" <> other.id, pub.id)
    Phoenix.PubSub.subscribe(ReplicantServer.PubSub, Feed.topic("collection:added:" <> other.id))

    {:ok, updated} =
      Documents.update_document(
        user.id,
        source.id,
        [%{"op" => "replace", "path" => "/title", "value" => "V2"}],
        source.content_hash
      )

    pub_id = pub.id

    assert_receive {:feed_change, %{doc_id: ^pub_id, kind: "upsert"},
                    %Document{id: ^pub_id, content: %{"title" => "V2"}}}

    assert Documents.get_document(pub.id).source_revision == updated.seq
  end

  test "a frozen publication ignores source updates", %{user: user, source: source} do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, frozen} = Publications.freeze(user.id, pub.id)

    {:ok, _} =
      Documents.update_document(
        user.id,
        source.id,
        [%{"op" => "replace", "path" => "/title", "value" => "V2"}],
        source.content_hash
      )

    after_update = Documents.get_document(pub.id)
    assert {after_update.content, after_update.seq} == {frozen.content, frozen.seq}
  end

  test "deleting the source freezes the publication and keeps it", %{user: user, source: source} do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, _} = Documents.delete_document(user.id, source.id)
    kept = Documents.get_document(pub.id)
    assert kept.frozen_at
    assert is_nil(kept.deleted_at)
    assert Publications.follow(user.id, source.id) == {:error, :not_found}
  end

  test "a non-following publication is untouched by source updates", %{user: user, source: source} do
    {:ok, pub} = Publications.publish(user.id, source.id)

    {:ok, _} =
      Documents.update_document(
        user.id,
        source.id,
        [%{"op" => "replace", "path" => "/title", "value" => "V2"}],
        source.content_hash
      )

    assert Documents.get_document(pub.id).content == pub.content
  end

  test "copy_to_user makes an editable copy linked to the publication", %{
    user: user,
    other: other,
    source: source
  } do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, _} = Collections.ensure_private("added:" <> other.id, other.id)
    {:ok, _} = Collections.add("added:" <> other.id, pub.id)
    assert {:ok, copy} = Publications.copy_to_user(other.id, pub.id)
    assert {copy.user_id, copy.read_only, copy.derived_from} == {other.id, false, pub.id}
    assert copy.content == pub.content
    assert copy.provenance["source_author_id"] == user.id
    assert copy.provenance["copied_from"] == pub.id
    assert copy.author_name == Accounts.display_name(other)
    assert copy.author_name != pub.author_name
  end

  test "copy_to_user refuses a publication the user cannot read", %{
    user: user,
    other: other,
    source: source
  } do
    {:ok, pub} = Publications.follow(user.id, source.id)
    assert Publications.copy_to_user(other.id, pub.id) == {:error, :not_found}
  end

  test "copy_to_user refuses an id that is not a UUID", %{other: other} do
    assert Publications.copy_to_user(other.id, "not-a-uuid") == {:error, :not_found}
  end

  test "copy_to_user still copies a frozen publication", %{
    user: user,
    other: other,
    source: source
  } do
    {:ok, pub} = Publications.follow(user.id, source.id)
    {:ok, _} = Collections.ensure_private("added:" <> other.id, other.id)
    {:ok, _} = Collections.add("added:" <> other.id, pub.id)
    {:ok, frozen} = Publications.freeze(user.id, pub.id)
    assert frozen.frozen_at
    assert {:ok, copy} = Publications.copy_to_user(other.id, pub.id)
    assert {copy.user_id, copy.derived_from} == {other.id, pub.id}
    assert copy.content == pub.content
  end

  test "freeze refuses a plain publication and leaves it unchanged", %{
    user: user,
    source: source
  } do
    {:ok, pub} = Publications.publish(user.id, source.id)
    assert Publications.freeze(user.id, pub.id) == {:error, :not_found}
    assert Repo.get!(Document, pub.id).frozen_at == nil
    assert {:ok, _} = Publications.publish_update(user.id, pub.id)
  end
end
